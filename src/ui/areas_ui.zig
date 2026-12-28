//! M5 layout (docs/m5/layout.md, D27, D36): resizable areas with no chrome.
//!
//! Dividers are the existing 1 pt `line.divider` hairlines; their grab zone is `hit.edge` (6 pt)
//! and invisible until the pointer is over it, when the line turns accent and the cursor becomes
//! a resize cursor. Draggable: arrangement ↔ bottom area, the track-header column, each track's
//! bottom edge, each device's right edge (devices_ui). Double-click any of them = default size.
//! The bottom area collapses to its header strip when dragged below `View.collapse_at`;
//! dragging (or clicking) the strip's divider, or Shift+Tab, brings it back.
//! Option+wheel over the track headers scales every track height. The device rack scrolls with
//! the wheel / trackpad, or by dragging empty space in a device.
//! All sizes are per-user view state (never in the project, never synced).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const devices = @import("devices_ui.zig");
const mixer = @import("mixer_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Id = core.Id;

pub const Divider = enum { bottom, headers };

// ------------------------------------------------------------------ geometry

pub fn dividerRect(v: *const View, L: Layout, which: Divider) Rect {
    const e = v.tok.hit_edge;
    return switch (which) {
        // the hairline at panel.y - 1
        .bottom => .{ .x = L.panel.x, .y = L.panel.y - 0.5 - e / 2, .w = L.panel.w, .h = e },
        // D117: headers on the right — the zone is the column's left edge, inside the header
        .headers => if (L.hdr_right) .{ .x = L.headers.x - 1, .y = L.ruler.y, .w = e, .h = L.arr.y + L.arr.h - L.ruler.y } else
        // the hairline at headers.w - 1; the zone stays left of the lanes (clip trim handles)
        .{ .x = L.headers.x + L.headers.w - e + 1, .y = L.ruler.y, .w = e, .h = L.arr.y + L.arr.h - L.ruler.y },
    };
}

/// Bottom edge of track `i`'s main row, in the header column.
pub fn trackResizeRect(v: *const View, L: Layout, i: usize) Rect {
    const e = v.tok.hit_edge;
    const row = v.trackRow(L, i);
    return .{ .x = L.headers.x, .y = row.y + row.h - e / 2, .w = @max(0, L.headers.w - e), .h = e };
}

pub fn dividerSize(v: *const View, L: Layout, which: Divider) f32 {
    return switch (which) {
        .bottom => L.panel.h,
        .headers => if (L.hdr_right) v.header_w else L.headers.w, // D117: the name strip's share
    };
}

// ------------------------------------------------------------------ drawing + hit nodes

/// After the panels, before overlays: grab zones (on top of what they border) and highlights.
pub fn emit(v: *View, e: *draw.Emitter, L: Layout, p: *const core.Project) void {
    const t = &v.tok;
    const full = Rect{ .w = L.w, .h = L.h };
    // track bottom edges (visible rows only)
    const n = p.tracks.items.len;
    for (0..n) |i| {
        if (mixer.hidden(v, p, i)) continue;
        const row = v.trackRow(L, i);
        if (row.y + row.h < L.arr.y or row.y > L.arr.y + L.arr.h) continue;
        const id = p.tracks.items[i].id;
        const hc = @import("live_hdr_ui.zig").headerClip(v, L, i); // Live layout: scrolling part or dock
        v.node(.{ .track_resize = id }, trackResizeRect(v, L, i), hc);
        if (v.dividerActive(.{ .track_resize = id })) e.rect(.{ .x = L.headers.x, .y = row.y + row.h - 1, .w = L.headers.w - 1, .h = 1 }, t.accent, 0, hc);
    }
    const hd = dividerRect(v, L, .headers);
    v.node(.{ .divider = .headers }, hd, full);
    if (v.dividerActive(.{ .divider = .headers })) e.rect(.{ .x = if (L.hdr_right) L.headers.x else L.headers.x + L.headers.w - 1, .y = hd.y, .w = 1, .h = hd.h }, t.accent, 0, full);
    v.node(.{ .divider = .bottom }, dividerRect(v, L, .bottom), full);
    if (v.dividerActive(.{ .divider = .bottom })) e.rect(.{ .x = L.panel.x, .y = L.panel.y - 1, .w = L.panel.w, .h = 1 }, t.accent, 0, full);
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, L: Layout, p: *const core.Project, target: vw.Target, x: f32, y: f32, clicks: u8) bool {
    switch (target) {
        .divider => |d| {
            if (clicks >= 2) {
                reset(v, d);
                return true;
            }
            v.drag = .{ .divider = .{ .which = d, .p0 = if (d == .headers) x else y, .size0 = dividerSize(v, L, d), .moved = false, .was_collapsed = v.bottom_collapsed, .h_before = v.bottom_h[@intFromEnum(v.bottom)] } };
        },
        .track_resize => |id| {
            if (clicks >= 2) {
                _ = v.track_hs.remove(id);
                return true;
            }
            v.drag = .{ .track_resize = .{ .track = id, .y0 = y, .h0 = v.trackH(id) } };
        },
        .dev_resize => |id| {
            if (clicks >= 2) {
                _ = v.dev_w.remove(id);
                return true;
            }
            const c = devices.column(v, L, p, id) orelse return true;
            v.drag = .{ .dev_resize = .{ .dev = id, .x0 = x, .w0 = c.w } };
        },
        .device_body => |id| {
            v.sel_device = id;
            v.rack_revealed = id; // clicking a device never jumps the rack
            v.drag = .{ .rack_pan = .{ .x0 = x, .s0 = v.rack_scroll } };
        },
        .rack => v.drag = .{ .rack_pan = .{ .x0 = x, .s0 = v.rack_scroll } },
        else => return false,
    }
    return true;
}

fn reset(v: *View, d: Divider) void {
    switch (d) {
        .bottom => {
            v.bottom_h[@intFromEnum(v.bottom)] = null;
            v.bottom_collapsed = false;
        },
        .headers => v.header_w = Layout.header_w_default,
    }
}

/// Header width bounds for this window (the lanes keep at least 120 pt).
pub fn headerMax(v: *const View) f32 {
    return @max(Layout.header_w_min, @min(Layout.header_w_max, v.w - 120));
}

pub fn pointerDrag(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32) void {
    switch (v.drag) {
        .divider => |*d| switch (d.which) {
            .bottom => {
                const s = d.size0 + (d.p0 - y);
                if (@abs(y - d.p0) >= 2) d.moved = true;
                if (!d.moved) return;
                if (s < View.collapse_at) {
                    v.bottom_collapsed = true; // restoring later brings back the size from before this drag
                    v.bottom_h[@intFromEnum(v.bottom)] = d.h_before;
                } else {
                    v.bottom_collapsed = false;
                    v.bottom_h[@intFromEnum(v.bottom)] = @min(@round(s), v.bottomMax());
                }
            },
            .headers => {
                if (@abs(x - d.p0) >= 1) d.moved = true;
                const dx = if (L.hdr_right) d.p0 - x else x - d.p0; // D117: right-hand headers grow leftwards
                v.header_w = std.math.clamp(@round(d.size0 + dx), Layout.header_w_min, headerMax(v));
            },
        },
        .track_resize => |d| {
            const live = @import("live_hdr_ui.zig");
            const h = std.math.clamp(live.snapHeight(v, @round(d.h0 + y - d.y0)), v.tok.track_h_min, View.track_h_max);
            if (d.all) { // Live: ⌥-drag sizes every track
                for (p.tracks.items) |tr| v.track_hs.put(v.gpa, tr.id, h) catch {};
                v.lh.unfold.clearRetainingCapacity();
            } else {
                v.track_hs.put(v.gpa, d.track, h) catch {};
                _ = v.lh.unfold.remove(d.track); // dragged open: no longer folded
            }
        },
        .dev_resize => |d| if (p.findDevice(d.dev)) |loc| {
            const dev = &p.tracks.items[loc.track].devices.items[loc.device];
            v.dev_w.put(v.gpa, d.dev, std.math.clamp(@round(d.w0 + x - d.x0), devices.minWidth(dev), devices.dev_w_max)) catch {};
        },
        .rack_pan => |d| v.rack_scroll = @max(0, d.s0 - (x - d.x0)),
        else => {},
    }
}

pub fn pointerUp(v: *View) void {
    switch (v.drag) {
        // a click on the collapsed strip's divider opens the area again
        .divider => |d| if (d.which == .bottom and !d.moved and d.was_collapsed) {
            v.bottom_collapsed = false;
        },
        else => {},
    }
}

/// Wheel: Option over the headers scales track heights; anything over the rack scrolls it.
pub fn scrolled(v: *View, L: Layout, p: *const core.Project, x: f32, y: f32, dx: f32, dy: f32, mods: T.Mods) bool {
    if (mods.alt and !mods.cmd and L.headers.contains(x, y)) {
        scaleTracks(v, @exp(-dy * 0.01));
        return true;
    }
    if (v.bottom == .devices and !v.bottom_collapsed and devices.rackRect(v, L, p).contains(x, y)) {
        const tr = devices.rackTrack(v, p) orelse return true;
        v.rack_scroll = std.math.clamp(v.rack_scroll + dx + dy, 0, devices.maxScroll(v, L, p, tr));
        return true;
    }
    return false;
}

/// Scale the default track height and every track's own height by `f`.
pub fn scaleTracks(v: *View, f: f32) void {
    const base = v.tok.track_h;
    v.track_scale = std.math.clamp(v.track_scale * f, v.tok.track_h_min / base, View.track_h_max / base);
    var it = v.track_hs.valueIterator();
    while (it.next()) |h| h.* = std.math.clamp(@round(h.* * f), v.tok.track_h_min, View.track_h_max);
}

// ------------------------------------------------------------------ MCP tree

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, L: Layout, p: *const core.Project) !void {
    const F = std.fmt.bufPrint;
    var b1: [192]u8 = undefined;
    var idb: [96]u8 = undefined;
    const put = View.put;
    const acts = "[\"drag\",\"double_click\"]";
    const shown = L.arr.w > 1 and L.arr.h > 1; // not under a maximised area
    try put(w, first, filter, .{ .id = "area.divider.bottom", .parent = "app", .role = "separator", .name = "Arrangement / bottom area", .rect = dividerRect(v, L, .bottom), .visible = shown, .extra = try F(&idb, ",\"collapsed\":{}", .{v.bottom_collapsed}), .value = try F(&b1, "{{\"size\":{d:.0},\"min\":{d:.0},\"max\":{d:.0},\"collapse_below\":{d:.0},\"editor\":\"{s}\"}}", .{ L.panel.h, Layout.panel_title_h, v.bottomMax(), View.collapse_at, @tagName(v.bottom) }), .actions = "[\"drag\",\"double_click\",\"click\"]" });
    try put(w, first, filter, .{ .id = "area.divider.headers", .parent = "app", .role = "separator", .name = "Track headers / lanes", .rect = dividerRect(v, L, .headers), .visible = shown, .value = try F(&b1, "{{\"size\":{d:.0},\"min\":{d:.0},\"max\":{d:.0}}}", .{ L.headers.w, Layout.header_w_min, headerMax(v) }), .actions = acts });
    var pidb: [96]u8 = undefined;
    for (p.tracks.items, 0..) |*tr, i| {
        const r = trackResizeRect(v, L, i);
        try put(w, first, filter, .{
            .id = try F(&idb, "arrangement.track.{d}.header.resize", .{tr.id}),
            .parent = try F(&pidb, "arrangement.track.{d}.header", .{tr.id}),
            .role = "separator",
            .name = "Track height",
            .rect = r,
            .visible = !mixer.hidden(v, p, i) and View.vis(r, L.arr),
            .value = try F(&b1, "{{\"size\":{d:.0},\"min\":{d:.0},\"max\":{d:.0},\"own\":{}}}", .{ v.trackH(tr.id), v.tok.track_h_min, View.track_h_max, v.track_hs.contains(tr.id) }),
            .actions = acts,
        });
    }
    if (v.bottom != .devices or v.bottom_collapsed) return;
    const tr = devices.rackTrack(v, p) orelse return;
    const rack = devices.rackRect(v, L, p);
    for (tr.devices.items) |*d| {
        const r = devices.resizeRect(v, L, p, d.id) orelse continue;
        const c = devices.column(v, L, p, d.id).?;
        try put(w, first, filter, .{
            .id = try F(&idb, "device_panel.device.{d}.resize", .{d.id}),
            .parent = try F(&pidb, "device_panel.device.{d}", .{d.id}),
            .role = "separator",
            .name = "Device width",
            .rect = r,
            .visible = View.vis(r, rack),
            .value = try F(&b1, "{{\"size\":{d:.0},\"min\":{d:.0},\"max\":{d:.0},\"auto\":{}}}", .{ c.w, devices.minWidth(d), devices.dev_w_max, !v.dev_w.contains(d.id) }),
            .actions = acts,
        });
    }
}
