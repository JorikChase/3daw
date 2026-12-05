//! Stub window for R8. Stands in for R4's Zig window + WebGPU renderer:
//! a retained widget tree, a layout pass, a software rasterizer into an RGBA
//! framebuffer, an input queue, and token-driven animations with a motion log.
//!
//! Everything here runs on the UI thread only. The MCP thread never touches
//! this state directly: it posts jobs to `Mailbox` (see main.zig) which the
//! UI thread drains once per frame.
const std = @import("std");
const png = @import("png.zig");

pub const W: u32 = 640;
pub const H: u32 = 400;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
    fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
};

pub const Role = enum { window, toolbar, panel, button, toggle, listitem, track, clip };

pub const Node = struct {
    id: []const u8,
    role: Role,
    name: []const u8,
    parent: i16,
    color: []const u8, // design token name, e.g. "surface.panel"
    rect: Rect = .{},
    clip: Rect = .{},
    visible: bool = true,
    enabled: bool = true,
    checked: ?bool = null,
    pressed: bool = false,
    selected: ?bool = null,
};

// ----- design tokens (loaded from design/tokens.json, the same file the app ships) -----

pub const Tokens = struct {
    colors: std.StringHashMapUnmanaged(u32) = .empty,
    durations: std.StringHashMapUnmanaged(f32) = .empty, // "base" -> 180
    easings: std.StringHashMapUnmanaged([4]f32) = .empty, // "exit" -> bezier

    pub fn load(arena: std.mem.Allocator, json_text: []const u8) !Tokens {
        var t: Tokens = .{};
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, json_text, .{});
        const colors = v.object.get("themes").?.object.get("dark").?.object.get("color").?.object;
        var it = colors.iterator();
        while (it.next()) |e| {
            const hex = e.value_ptr.object.get("value").?.string; // "#rrggbb"
            const rgb = try std.fmt.parseInt(u32, hex[1..7], 16);
            try t.colors.put(arena, e.key_ptr.*, rgb);
        }
        const motion = v.object.get("motion").?.object;
        var dit = motion.get("duration").?.object.iterator();
        while (dit.next()) |e| {
            const n = e.value_ptr.object.get("value").?;
            const ms: f32 = switch (n) {
                .integer => |i| @floatFromInt(i),
                .float => |f| @floatCast(f),
                else => return error.BadToken,
            };
            try t.durations.put(arena, e.key_ptr.*, ms);
        }
        var eit = motion.get("easing").?.object.iterator();
        while (eit.next()) |e| {
            const s = e.value_ptr.object.get("value").?.string;
            try t.easings.put(arena, e.key_ptr.*, parseEasing(s));
        }
        return t;
    }

    fn parseEasing(s: []const u8) [4]f32 {
        if (std.mem.eql(u8, s, "linear")) return .{ 0, 0, 1, 1 };
        // "cubic-bezier(a, b, c, d)"
        const open = std.mem.indexOfScalar(u8, s, '(') orelse return .{ 0, 0, 1, 1 };
        var out: [4]f32 = .{ 0, 0, 1, 1 };
        var it = std.mem.tokenizeAny(u8, s[open + 1 ..], ", )");
        var i: usize = 0;
        while (it.next()) |tok| : (i += 1) {
            if (i >= 4) break;
            out[i] = std.fmt.parseFloat(f32, tok) catch 0;
        }
        return out;
    }

    fn color(t: *const Tokens, name: []const u8) u32 {
        return t.colors.get(name) orelse 0xff00ff;
    }
};

/// CSS-style cubic-bezier: solve x(t)=p for t by Newton + bisection, return y(t).
pub fn bezier(e: [4]f32, p: f32) f32 {
    if (p <= 0) return 0;
    if (p >= 1) return 1;
    const x1 = e[0];
    const y1 = e[1];
    const x2 = e[2];
    const y2 = e[3];
    const bx = struct {
        fn f(a: f32, b: f32, t: f32) f32 {
            const u = 1 - t;
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t;
        }
    }.f;
    var lo: f32 = 0;
    var hi: f32 = 1;
    var t: f32 = p;
    for (0..24) |_| {
        const x = bx(x1, x2, t);
        if (@abs(x - p) < 1e-5) break;
        if (x < p) lo = t else hi = t;
        t = (lo + hi) / 2;
    }
    return bx(y1, y2, t);
}

// ----- animations + motion log (what the UX workflow runner checks) -----

pub const Prop = enum { width, height };

const Anim = struct {
    node: u16,
    prop: Prop,
    from: f32,
    to: f32,
    start_ns: i96,
    dur_ms: f32,
    easing: [4]f32,
    log_index: usize,
};

pub const MotionEntry = struct {
    seq: u32,
    node: []const u8,
    property: Prop,
    from: f32,
    to: f32,
    duration_token: []const u8,
    easing_token: []const u8,
    declared_ms: f32,
    start_frame: u64,
    end_frame: ?u64 = null,
    start_ms: f64,
    end_ms: ?f64 = null,
    measured_ms: ?f64 = null,
    interrupted: bool = false,
};

pub const InputEvent = struct {
    kind: enum { pointer_down, pointer_up },
    x: f32,
    y: f32,
    source: enum { os, mcp },
};

pub const App = struct {
    gpa: std.mem.Allocator,
    tokens: Tokens,
    nodes: std.ArrayList(Node) = .empty,
    fb: []u8,
    frame: u64 = 0,
    t0_ns: i96 = 0,
    now_ns: i96 = 0,
    reduced_motion: bool = false,

    // animated layout values
    browser_w: f32 = 160,
    detail_h: f32 = 100,
    browser_open: bool = true,
    detail_open: bool = true,

    anims: std.ArrayList(Anim) = .empty,
    motion_log: std.ArrayList(MotionEntry) = .empty,
    input: std.ArrayList(InputEvent) = .empty,
    pressed_node: ?u16 = null,
    last_hit: ?u16 = null,
    last_feedback_frame: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, tokens: Tokens, now_ns: i96) !App {
        var app: App = .{
            .gpa = gpa,
            .tokens = tokens,
            .fb = try gpa.alloc(u8, W * H * 4),
            .t0_ns = now_ns,
            .now_ns = now_ns,
        };
        try app.build();
        app.layout();
        app.render();
        return app;
    }

    fn add(app: *App, n: Node) !i16 {
        try app.nodes.append(app.gpa, n);
        return @intCast(app.nodes.items.len - 1);
    }

    fn build(app: *App) !void {
        const root = try app.add(.{ .id = "app", .role = .window, .name = "3DAW (R8 stub)", .parent = -1, .color = "bg.app" });
        const tb = try app.add(.{ .id = "transport", .role = .toolbar, .name = "Transport", .parent = root, .color = "surface.raised" });
        _ = try app.add(.{ .id = "transport.play", .role = .toggle, .name = "Play", .parent = tb, .color = "surface.panel", .checked = false });
        _ = try app.add(.{ .id = "transport.record", .role = .toggle, .name = "Record", .parent = tb, .color = "surface.panel", .checked = false });
        _ = try app.add(.{ .id = "view.toggle_browser", .role = .button, .name = "Toggle Browser", .parent = tb, .color = "surface.panel" });
        _ = try app.add(.{ .id = "view.toggle_detail", .role = .button, .name = "Toggle Detail View", .parent = tb, .color = "surface.panel" });
        const br = try app.add(.{ .id = "browser", .role = .panel, .name = "Browser", .parent = root, .color = "surface.panel" });
        _ = try app.add(.{ .id = "browser.item.drums", .role = .listitem, .name = "Drums", .parent = br, .color = "surface.raised", .selected = false });
        _ = try app.add(.{ .id = "browser.item.synths", .role = .listitem, .name = "Synths", .parent = br, .color = "surface.raised", .selected = false });
        _ = try app.add(.{ .id = "browser.item.fx", .role = .listitem, .name = "Audio Effects", .parent = br, .color = "surface.raised", .selected = false });
        const ar = try app.add(.{ .id = "arrangement", .role = .panel, .name = "Arrangement", .parent = root, .color = "surface.inset" });
        const track_ids = [_][]const u8{ "track.1", "track.2", "track.3" };
        const clip_ids = [_][]const u8{ "clip.1", "clip.2", "clip.3" };
        const names = [_][]const u8{ "1 Audio", "2 Audio", "3 Audio" };
        for (track_ids, clip_ids, names) |tid, cid, nm| {
            const t = try app.add(.{ .id = tid, .role = .track, .name = nm, .parent = ar, .color = "surface.raised", .selected = false });
            _ = try app.add(.{ .id = cid, .role = .clip, .name = "Clip", .parent = t, .color = "accent.soft", .selected = false });
        }
        _ = try app.add(.{ .id = "detail", .role = .panel, .name = "Detail View", .parent = root, .color = "surface.panel" });
    }

    pub fn find(app: *const App, id: []const u8) ?u16 {
        for (app.nodes.items, 0..) |n, i| if (std.mem.eql(u8, n.id, id)) return @intCast(i);
        return null;
    }

    fn setRect(app: *App, id: []const u8, r: Rect) void {
        const i = app.find(id).?;
        app.nodes.items[i].rect = r;
    }

    /// Layout pass: computes rects from the (animated) panel sizes.
    pub fn layout(app: *App) void {
        const fw: f32 = @floatFromInt(W);
        const fh: f32 = @floatFromInt(H);
        const top: f32 = 32;
        const bw = app.browser_w;
        const dh = app.detail_h;
        app.setRect("app", .{ .w = fw, .h = fh });
        app.setRect("transport", .{ .w = fw, .h = top });
        app.setRect("transport.play", .{ .x = 8, .y = 4, .w = 48, .h = 24 });
        app.setRect("transport.record", .{ .x = 60, .y = 4, .w = 48, .h = 24 });
        app.setRect("view.toggle_browser", .{ .x = 480, .y = 4, .w = 72, .h = 24 });
        app.setRect("view.toggle_detail", .{ .x = 560, .y = 4, .w = 72, .h = 24 });
        app.setRect("browser", .{ .x = 0, .y = top, .w = bw, .h = fh - top - dh });
        const items = [_][]const u8{ "browser.item.drums", "browser.item.synths", "browser.item.fx" };
        for (items, 0..) |id, k| {
            const kf: f32 = @floatFromInt(k);
            // Items keep their natural width and get clipped by the panel (like a real slide-out).
            app.setRect(id, .{ .x = bw - 160 + 8, .y = top + 8 + kf * 22, .w = 144, .h = 20 });
        }
        app.setRect("arrangement", .{ .x = bw, .y = top, .w = fw - bw, .h = fh - top - dh });
        const tracks = [_][]const u8{ "track.1", "track.2", "track.3" };
        const clips = [_][]const u8{ "clip.1", "clip.2", "clip.3" };
        for (tracks, clips, 0..) |tid, cid, k| {
            const kf: f32 = @floatFromInt(k);
            const y = top + 4 + kf * 48;
            app.setRect(tid, .{ .x = bw + 4, .y = y, .w = fw - bw - 8, .h = 44 });
            app.setRect(cid, .{ .x = bw + 110 + kf * 40, .y = y + 4, .w = 120, .h = 36 });
        }
        app.setRect("detail", .{ .x = 0, .y = fh - dh, .w = fw, .h = dh });

        // visibility + clip rects (parents precede children in `nodes`)
        for (app.nodes.items) |*n| {
            if (n.parent < 0) {
                n.clip = n.rect;
            } else {
                const p = app.nodes.items[@intCast(n.parent)];
                n.clip = n.rect.intersect(p.clip);
            }
            n.visible = n.clip.w >= 0.5 and n.clip.h >= 0.5 and
                (n.parent < 0 or app.nodes.items[@intCast(n.parent)].visible);
        }
    }

    pub fn render(app: *App) void {
        for (app.nodes.items) |n| {
            if (!n.visible) continue;
            var col = app.tokens.color(n.color);
            if (n.checked == true) {
                col = if (std.mem.eql(u8, n.id, "transport.record"))
                    app.tokens.color("state.record")
                else
                    app.tokens.color("state.play");
            } else if (n.pressed) {
                col = app.tokens.color("surface.hover");
            } else if (n.selected == true) {
                col = app.tokens.color("accent");
            }
            app.fill(n.clip, col);
        }
    }

    fn fill(app: *App, r: Rect, rgb: u32) void {
        const x0: u32 = @intFromFloat(@max(0, @round(r.x)));
        const y0: u32 = @intFromFloat(@max(0, @round(r.y)));
        const x1: u32 = @min(W, @as(u32, @intFromFloat(@max(0, @round(r.x + r.w)))));
        const y1: u32 = @min(H, @as(u32, @intFromFloat(@max(0, @round(r.y + r.h)))));
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                const o = (y * W + x) * 4;
                app.fb[o + 0] = @truncate(rgb >> 16);
                app.fb[o + 1] = @truncate(rgb >> 8);
                app.fb[o + 2] = @truncate(rgb);
                app.fb[o + 3] = 255;
            }
        }
    }

    /// Hit test: deepest visible, enabled node under the point.
    pub fn hitTest(app: *const App, x: f32, y: f32) ?u16 {
        var best: ?u16 = null;
        for (app.nodes.items, 0..) |n, i| {
            if (n.visible and n.enabled and n.clip.contains(x, y)) best = @intCast(i);
        }
        return best;
    }

    pub fn ms(app: *const App, ns: i96) f64 {
        return @as(f64, @floatFromInt(ns - app.t0_ns)) / 1e6;
    }

    /// Input path shared by OS events and MCP-injected events.
    pub fn processInput(app: *App) !void {
        for (app.input.items) |ev| {
            switch (ev.kind) {
                .pointer_down => {
                    const hit = app.hitTest(ev.x, ev.y);
                    app.last_hit = hit;
                    if (hit) |h| {
                        app.pressed_node = h;
                        app.nodes.items[h].pressed = true;
                    }
                },
                .pointer_up => {
                    const hit = app.hitTest(ev.x, ev.y);
                    if (app.pressed_node) |p| {
                        app.nodes.items[p].pressed = false;
                        if (hit != null and hit.? == p) try app.activate(p);
                    }
                    app.pressed_node = null;
                },
            }
            app.last_feedback_frame = app.frame;
        }
        app.input.clearRetainingCapacity();
    }

    fn activate(app: *App, i: u16) !void {
        const n = &app.nodes.items[i];
        if (n.checked) |c| n.checked = !c;
        if (n.selected) |s| n.selected = !s;
        if (std.mem.eql(u8, n.id, "view.toggle_browser")) {
            app.browser_open = !app.browser_open;
            try app.animate(app.find("browser").?, .width, if (app.browser_open) 160 else 0, "base", if (app.browser_open) "enter" else "exit");
        } else if (std.mem.eql(u8, n.id, "view.toggle_detail")) {
            app.detail_open = !app.detail_open;
            try app.animate(app.find("detail").?, .height, if (app.detail_open) 100 else 0, "base", if (app.detail_open) "enter" else "exit");
        }
    }

    fn propPtr(app: *App, p: Prop) *f32 {
        return switch (p) {
            .width => &app.browser_w,
            .height => &app.detail_h,
        };
    }

    /// Starts an animation from the *current* value (interruptible, never blocks input).
    fn animate(app: *App, node: u16, prop: Prop, to: f32, dur_tok: []const u8, ease_tok: []const u8) !void {
        // interrupt a running animation on the same property
        var k: usize = 0;
        while (k < app.anims.items.len) {
            const a = app.anims.items[k];
            if (a.node == node and a.prop == prop) {
                app.motion_log.items[a.log_index].interrupted = true;
                app.motion_log.items[a.log_index].end_frame = app.frame;
                app.motion_log.items[a.log_index].end_ms = app.ms(app.now_ns);
                _ = app.anims.swapRemove(k);
            } else k += 1;
        }
        const declared = app.tokens.durations.get(dur_tok) orelse return error.UnknownToken;
        const dur = if (app.reduced_motion) 0 else declared;
        const from = app.propPtr(prop).*;
        try app.motion_log.append(app.gpa, .{
            .seq = @intCast(app.motion_log.items.len),
            .node = app.nodes.items[node].id,
            .property = prop,
            .from = from,
            .to = to,
            .duration_token = dur_tok,
            .easing_token = ease_tok,
            .declared_ms = dur,
            .start_frame = app.frame,
            .start_ms = app.ms(app.now_ns),
        });
        try app.anims.append(app.gpa, .{
            .node = node,
            .prop = prop,
            .from = from,
            .to = to,
            .start_ns = app.now_ns,
            .dur_ms = dur,
            .easing = app.tokens.easings.get(ease_tok) orelse .{ 0, 0, 1, 1 },
            .log_index = app.motion_log.items.len - 1,
        });
    }

    fn stepAnims(app: *App) void {
        var k: usize = 0;
        while (k < app.anims.items.len) {
            const a = app.anims.items[k];
            const elapsed: f32 = @floatCast(@as(f64, @floatFromInt(app.now_ns - a.start_ns)) / 1e6);
            const p: f32 = if (a.dur_ms <= 0) 1 else @min(1, elapsed / a.dur_ms);
            app.propPtr(a.prop).* = a.from + (a.to - a.from) * bezier(a.easing, p);
            if (p >= 1) {
                const e = &app.motion_log.items[a.log_index];
                e.end_frame = app.frame;
                e.end_ms = app.ms(app.now_ns);
                e.measured_ms = e.end_ms.? - e.start_ms;
                _ = app.anims.swapRemove(k);
            } else k += 1;
        }
    }

    pub fn idle(app: *const App) bool {
        return app.anims.items.len == 0 and app.input.items.len == 0;
    }

    /// One frame on the UI thread. MCP jobs are drained by the caller before this.
    pub fn tick(app: *App, now_ns: i96) !void {
        app.now_ns = now_ns;
        app.frame += 1;
        try app.processInput();
        app.stepAnims();
        app.layout();
        app.render();
    }

    // ----- MCP-facing views (called on the UI thread from the job drain) -----

    pub fn writeTree(app: *const App, s: *std.json.Stringify) !void {
        try s.beginObject();
        try s.objectField("schema");
        try s.write("3daw.ui-tree/0.1");
        try s.objectField("frame");
        try s.write(app.frame);
        try s.objectField("time_ms");
        try s.write(app.ms(app.now_ns));
        try s.objectField("window");
        try s.write(.{ .w = W, .h = H, .scale = 1.0 });
        try s.objectField("animating");
        try s.write(app.anims.items.len > 0);
        try s.objectField("root");
        try app.writeNode(s, 0);
        try s.endObject();
    }

    fn writeNode(app: *const App, s: *std.json.Stringify, i: usize) !void {
        const n = app.nodes.items[i];
        try s.beginObject();
        try s.objectField("id");
        try s.write(n.id);
        try s.objectField("role");
        try s.write(@tagName(n.role));
        try s.objectField("name");
        try s.write(n.name);
        try s.objectField("bounds");
        try s.write(.{ .x = n.rect.x, .y = n.rect.y, .w = n.rect.w, .h = n.rect.h });
        try s.objectField("visible_bounds");
        try s.write(.{ .x = n.clip.x, .y = n.clip.y, .w = n.clip.w, .h = n.clip.h });
        try s.objectField("states");
        try s.beginObject();
        try s.objectField("visible");
        try s.write(n.visible);
        try s.objectField("enabled");
        try s.write(n.enabled);
        try s.objectField("pressed");
        try s.write(n.pressed);
        if (n.checked) |c| {
            try s.objectField("checked");
            try s.write(c);
        }
        if (n.selected) |c| {
            try s.objectField("selected");
            try s.write(c);
        }
        try s.endObject();
        try s.objectField("actions");
        switch (n.role) {
            .button => try s.write(.{"press"}),
            .toggle => try s.write(.{"toggle"}),
            .listitem, .track, .clip => try s.write(.{"select"}),
            else => try s.write(.{}),
        }
        try s.objectField("children");
        try s.beginArray();
        for (app.nodes.items, 0..) |c, ci| {
            if (c.parent == @as(i16, @intCast(i))) try app.writeNode(s, ci);
        }
        try s.endArray();
        try s.endObject();
    }

    pub fn writeMotionLog(app: *const App, s: *std.json.Stringify, since: u32) !void {
        try s.beginObject();
        try s.objectField("frame");
        try s.write(app.frame);
        try s.objectField("reduced_motion");
        try s.write(app.reduced_motion);
        try s.objectField("entries");
        try s.beginArray();
        for (app.motion_log.items) |e| if (e.seq >= since) try s.write(e);
        try s.endArray();
        try s.endObject();
    }

    pub fn screenshotPng(app: *const App, gpa: std.mem.Allocator, node: ?u16) ![]u8 {
        if (node) |i| {
            const c = app.nodes.items[i].clip;
            const x0: u32 = @intFromFloat(@round(c.x));
            const y0: u32 = @intFromFloat(@round(c.y));
            const cw: u32 = @intFromFloat(@round(c.w));
            const ch: u32 = @intFromFloat(@round(c.h));
            if (cw == 0 or ch == 0) return error.NodeNotVisible;
            const buf = try gpa.alloc(u8, cw * ch * 4);
            defer gpa.free(buf);
            for (0..ch) |y| @memcpy(buf[y * cw * 4 ..][0 .. cw * 4], app.fb[((y0 + y) * W + x0) * 4 ..][0 .. cw * 4]);
            return png.encodeRgba(gpa, cw, ch, buf);
        }
        return png.encodeRgba(gpa, W, H, app.fb);
    }
};

test "bezier endpoints and monotone" {
    const e = [4]f32{ 0.2, 0, 0, 1 };
    try std.testing.expectEqual(@as(f32, 0), bezier(e, 0));
    try std.testing.expectEqual(@as(f32, 1), bezier(e, 1));
    try std.testing.expect(bezier(e, 0.5) > 0.5);
}
