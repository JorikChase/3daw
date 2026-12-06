//! Glue between Clay and 3DAW's UI stack: a declaration builder with Zig defaults, token
//! colours, text measured with our glyph atlas (src/ui text), a registry that maps Clay element
//! ids → stable MCP ids/roles, custom-draw payloads, and the Clay render-command → src/ui draw-list
//! converter (same Instance format and renderer as the real app).
const std = @import("std");
const ui = @import("ui");
const clay = @import("clay.zig");
const c = clay.c;
const tk = ui.tokens;
const draw = ui.draw;
const Rect = draw.Rect;

pub fn col(rgba: tk.Rgba) c.Clay_Color {
    return .{ .r = @floatFromInt(rgba & 0xff), .g = @floatFromInt((rgba >> 8) & 0xff), .b = @floatFromInt((rgba >> 16) & 0xff), .a = @floatFromInt(rgba >> 24) };
}
fn toRgba(cc: c.Clay_Color) tk.Rgba {
    return tk.rgba(@intFromFloat(@round(cc.r)), @intFromFloat(@round(cc.g)), @intFromFloat(@round(cc.b)), @intFromFloat(@round(cc.a)));
}

/// Custom-drawn leaves (things a box model cannot express): icons, meters, curves, knobs.
pub const Custom = union(enum) {
    play: bool,
    stop,
    record: bool,
    meter: [2]f32,
    eq_curve: EqCurve,
    knob: struct { value: f32 },
    xy: struct { x: f32, y: f32 },
    adsr: [4]f32,
    pub const EqCurve = struct { bands: [8]Band, sel: ?u8 };
    pub const Band = struct { on: bool, freq: f32, gain: f32, q: f32, color: tk.Rgba };
};

pub const Node = struct { id: []const u8, parent: []const u8, role: []const u8, name: []const u8 };

pub const Kit = struct {
    gpa: std.mem.Allocator,
    tok: tk.Tokens,
    glyphs: ?draw.Glyphs = null,
    scale: f32 = 2,
    frame_arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    customs: std.ArrayList(Custom) = .empty,
    clay_mem: []u8 = &.{},
    parent_stack: [32][]const u8 = undefined,
    depth: usize = 0,

    pub fn init(gpa: std.mem.Allocator, tok: tk.Tokens, w: f32, h: f32, max_elements: i32) !*Kit {
        const k = try gpa.create(Kit);
        k.* = .{ .gpa = gpa, .tok = tok, .frame_arena = std.heap.ArenaAllocator.init(gpa) };
        c.Clay_SetMaxElementCount(max_elements);
        c.Clay_SetMaxMeasureTextCacheWordCount(max_elements * 2);
        const size = c.Clay_MinMemorySize();
        k.clay_mem = try gpa.alloc(u8, size);
        const arena = c.Clay_CreateArenaWithCapacityAndMemory(size, k.clay_mem.ptr);
        _ = c.Clay_Initialize(arena, .{ .width = w, .height = h }, .{ .errorHandlerFunction = onError, .userData = null });
        c.Clay_SetMeasureTextFunction(measure, k);
        try k.customs.ensureTotalCapacity(gpa, 4096);
        return k;
    }

    pub fn deinit(k: *Kit) void {
        k.frame_arena.deinit();
        k.nodes.deinit(k.gpa);
        k.customs.deinit(k.gpa);
        k.gpa.free(k.clay_mem);
        k.gpa.destroy(k);
    }

    pub var errors: usize = 0;
    pub var quiet: bool = false;
    fn onError(e: c.Clay_ErrorData) callconv(.c) void {
        errors += 1;
        if (!quiet) std.log.err("clay: {s}", .{e.errorText.chars[0..@intCast(e.errorText.length)]});
    }

    fn facePt(k: *const Kit, font: u16) f32 {
        return switch (font) {
            0 => k.tok.font_sm,
            1 => k.tok.font_xs,
            2 => k.tok.font_micro,
            else => k.tok.font_xl,
        };
    }

    fn emitter(k: *const Kit, out: []draw.Instance) draw.Emitter {
        return .{ .out = out, .s = k.scale, .glyphs = k.glyphs, .face_pt = .{ k.tok.font_sm, k.tok.font_xs, k.tok.font_micro, k.tok.font_xl } };
    }

    /// Clay's text measurement = our glyph atlas (points). Line height 1.35 em.
    fn measure(s: c.Clay_StringSlice, cfg: [*c]c.Clay_TextElementConfig, ud: ?*anyopaque) callconv(.c) c.Clay_Dimensions {
        const k: *Kit = @ptrCast(@alignCast(ud));
        const e = k.emitter(&.{});
        const face: draw.Face = @enumFromInt(@min(cfg.*.fontId, 3));
        return .{ .width = e.measure(face, s.chars[0..@intCast(s.length)]), .height = @round(k.facePt(cfg.*.fontId) * 1.35) };
    }

    pub fn begin(k: *Kit, w: f32, h: f32, pointer: [2]f32, down: bool) void {
        _ = k.frame_arena.reset(.retain_capacity);
        k.nodes.clearRetainingCapacity();
        k.customs.clearRetainingCapacity();
        k.depth = 0;
        c.Clay_SetLayoutDimensions(.{ .width = w, .height = h });
        c.Clay_SetPointerState(.{ .x = pointer[0], .y = pointer[1] }, down);
        c.Clay_BeginLayout();
    }

    pub fn end(_: *Kit) c.Clay_RenderCommandArray {
        return c.Clay_EndLayout();
    }

    pub fn fmt(k: *Kit, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(k.frame_arena.allocator(), f, args) catch "";
    }

    pub fn custom(k: *Kit, v: Custom) *anyopaque {
        k.customs.appendAssumeCapacity(v);
        return &k.customs.items[k.customs.items.len - 1];
    }

    // ------------------------------------------------------------ declarations

    pub const El = struct {
        /// Stable MCP id; registers the element in the tree (role/name below).
        id: ?[]const u8 = null,
        role: []const u8 = "group",
        name: []const u8 = "",
        w: c.Clay_SizingAxis = clay.fit(),
        h: c.Clay_SizingAxis = clay.fit(),
        pad: c.Clay_Padding = .{},
        gap: u16 = 0,
        vertical: bool = false,
        ax: c_uint = c.CLAY_ALIGN_X_LEFT,
        ay: c_uint = c.CLAY_ALIGN_Y_TOP,
        bg: ?tk.Rgba = null,
        radius: f32 = 0,
        border: ?struct { color: tk.Rgba, width: u16 = 1 } = null,
        clip_v: bool = false,
        child_offset: [2]f32 = .{ 0, 0 },
        floating: ?struct { offset: [2]f32, z: i16 = 10, center_top: bool = true } = null,
        custom: ?*anyopaque = null,
        /// Explicit Clay id without MCP registration (CLAY_IDI-style: label hash + index).
        raw_id: ?c.Clay_ElementId = null,
    };

    /// Opens an element (close with `close()`); registers it in the MCP tree when it has an id.
    pub fn open(k: *Kit, e: El) void {
        var d = std.mem.zeroes(c.Clay_ElementDeclaration);
        if (e.raw_id) |rid| d.id = rid;
        if (e.id) |s| {
            d.id = clay.id(s);
            const parent = if (k.depth > 0) k.parent_stack[k.depth - 1] else "";
            k.nodes.append(k.gpa, .{ .id = s, .parent = parent, .role = e.role, .name = e.name }) catch {};
        }
        d.layout.sizing = .{ .width = e.w, .height = e.h };
        d.layout.padding = e.pad;
        d.layout.childGap = e.gap;
        d.layout.layoutDirection = @intCast(if (e.vertical) c.CLAY_TOP_TO_BOTTOM else c.CLAY_LEFT_TO_RIGHT);
        d.layout.childAlignment = .{ .x = @intCast(e.ax), .y = @intCast(e.ay) };
        if (e.bg) |b| d.backgroundColor = col(b);
        d.cornerRadius = .{ .topLeft = e.radius, .topRight = e.radius, .bottomLeft = e.radius, .bottomRight = e.radius };
        if (e.border) |b| d.border = .{ .color = col(b.color), .width = .{ .left = b.width, .right = b.width, .top = b.width, .bottom = b.width, .betweenChildren = 0 } };
        if (e.clip_v) d.clip = .{ .horizontal = true, .vertical = true, .childOffset = .{ .x = e.child_offset[0], .y = e.child_offset[1] } };
        if (e.floating) |f| {
            d.floating.offset = .{ .x = f.offset[0], .y = f.offset[1] };
            d.floating.zIndex = f.z;
            d.floating.attachTo = @intCast(c.CLAY_ATTACH_TO_ROOT);
            d.floating.attachPoints = .{ .element = @intCast(if (f.center_top) c.CLAY_ATTACH_POINT_CENTER_TOP else c.CLAY_ATTACH_POINT_LEFT_TOP), .parent = @intCast(if (f.center_top) c.CLAY_ATTACH_POINT_CENTER_TOP else c.CLAY_ATTACH_POINT_LEFT_TOP) };
            d.floating.pointerCaptureMode = @intCast(c.CLAY_POINTER_CAPTURE_MODE_CAPTURE);
        }
        if (e.custom) |p| d.custom = .{ .customData = p };
        clay.open(d);
        if (k.depth < k.parent_stack.len) {
            k.parent_stack[k.depth] = e.id orelse (if (k.depth > 0) k.parent_stack[k.depth - 1] else "");
            k.depth += 1;
        }
    }
    pub fn close(k: *Kit) void {
        clay.close();
        k.depth -|= 1;
    }
    pub fn leaf(k: *Kit, e: El) void {
        k.open(e);
        k.close();
    }

    pub fn text(k: *Kit, s: []const u8, face: draw.Face, color: tk.Rgba) void {
        clay.text(s, .{ .textColor = col(color), .fontId = @intFromEnum(face), .fontSize = @intFromFloat(k.facePt(@intFromEnum(face))), .wrapMode = @intCast(c.CLAY_TEXT_WRAP_NONE) });
    }

    // ------------------------------------------------------------ hit-testing + tree

    /// Topmost registered element under the pointer (Clay_GetPointerOverIds, innermost last).
    pub fn hit(k: *const Kit) ?[]const u8 {
        const arr = c.Clay_GetPointerOverIds();
        var i: i32 = arr.length;
        while (i > 0) {
            i -= 1;
            const eid = arr.internalArray[@intCast(i)];
            for (k.nodes.items) |n| if (clay.id(n.id).id == eid.id) return n.id;
        }
        return null;
    }

    pub fn bounds(_: *const Kit, s: []const u8) ?Rect {
        const d = c.Clay_GetElementData(clay.id(s));
        if (!d.found) return null;
        return .{ .x = d.boundingBox.x, .y = d.boundingBox.y, .w = d.boundingBox.width, .h = d.boundingBox.height };
    }

    /// R8 `3daw.ui-tree/1` flat node table from the registry + Clay's computed boxes.
    pub fn writeTree(k: *const Kit, w: *std.Io.Writer) !void {
        try w.writeAll("{\"schema\":\"3daw.ui-tree/1\",\"source\":\"clay\",\"nodes\":[");
        for (k.nodes.items, 0..) |n, i| {
            const b = k.bounds(n.id) orelse Rect{};
            try w.print("{s}{{\"id\":\"{s}\",\"parent\":\"{s}\",\"role\":\"{s}\",\"name\":\"{s}\",\"bounds\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}", .{ if (i == 0) "" else ",", n.id, n.parent, n.role, n.name, b.x, b.y, b.w, b.h });
        }
        try w.writeAll("]}\n");
    }

    // ------------------------------------------------------------ render commands → draw list

    pub fn toDrawList(k: *Kit, cmds: *c.Clay_RenderCommandArray, out: []draw.Instance) usize {
        var e = k.emitter(out);
        const t = &k.tok;
        var clips: [16]Rect = undefined;
        var nclip: usize = 1;
        clips[0] = .{ .w = 100_000, .h = 100_000 };
        var i: i32 = 0;
        while (i < cmds.length) : (i += 1) {
            const cmd = c.Clay_RenderCommandArray_Get(cmds, i);
            const bb = cmd.*.boundingBox;
            const r = Rect{ .x = bb.x, .y = bb.y, .w = bb.width, .h = bb.height };
            const clip = clips[nclip - 1];
            switch (cmd.*.commandType) {
                c.CLAY_RENDER_COMMAND_TYPE_RECTANGLE => {
                    const rd = cmd.*.renderData.rectangle;
                    e.rect(r, toRgba(rd.backgroundColor), rd.cornerRadius.topLeft, clip);
                },
                c.CLAY_RENDER_COMMAND_TYPE_BORDER => {
                    const bd = cmd.*.renderData.border;
                    const bc = toRgba(bd.color);
                    const wl: f32 = @floatFromInt(bd.width.left);
                    const wt: f32 = @floatFromInt(bd.width.top);
                    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = wt }, bc, 0, clip);
                    e.rect(.{ .x = r.x, .y = r.y + r.h - wt, .w = r.w, .h = wt }, bc, 0, clip);
                    e.rect(.{ .x = r.x, .y = r.y, .w = wl, .h = r.h }, bc, 0, clip);
                    e.rect(.{ .x = r.x + r.w - wl, .y = r.y, .w = wl, .h = r.h }, bc, 0, clip);
                },
                c.CLAY_RENDER_COMMAND_TYPE_TEXT => {
                    const td = cmd.*.renderData.text;
                    const face: draw.Face = @enumFromInt(@min(td.fontId, 3));
                    const pt = k.facePt(td.fontId);
                    const s = td.stringContents.chars[0..@intCast(td.stringContents.length)];
                    e.text(face, s, r.x, @round(r.y + r.h / 2 + pt * 0.36), toRgba(td.textColor), clip);
                },
                c.CLAY_RENDER_COMMAND_TYPE_SCISSOR_START => {
                    if (nclip < clips.len) {
                        clips[nclip] = r.intersect(clip);
                        nclip += 1;
                    }
                },
                c.CLAY_RENDER_COMMAND_TYPE_SCISSOR_END => nclip = @max(1, nclip - 1),
                c.CLAY_RENDER_COMMAND_TYPE_CUSTOM => {
                    const p: *const Custom = @ptrCast(@alignCast(cmd.*.renderData.custom.customData));
                    drawCustom(&e, t, p.*, r, clip);
                },
                else => {},
            }
        }
        return e.n;
    }
};

// ------------------------------------------------------------ custom drawing

fn bell(f: f32, b: Custom.Band) f32 {
    const d = @log(f / b.freq) * b.q;
    return b.gain * @exp(-d * d);
}
pub fn gx(r: Rect, f: f32) f32 {
    return r.x + r.w * @log(f / 20.0) / @log(@as(f32, 1000));
}
pub fn gy(r: Rect, db: f32) f32 {
    return r.y + r.h * (0.5 - db / 36);
}

fn drawCustom(e: *draw.Emitter, t: *const tk.Tokens, v: Custom, r: Rect, clip: Rect) void {
    switch (v) {
        .play => |on| {
            e.rect(r, if (on) t.state_play else t.surface_hover, t.radius_sm, clip);
            e.triangle(.{ .x = r.x + r.w / 2 - 4, .y = r.y + r.h / 2 - 6, .w = 10, .h = 12 }, if (on) tk.rgba(0, 0, 0, 255) else t.text_primary, clip);
        },
        .stop => {
            e.rect(r, t.surface_hover, t.radius_sm, clip);
            e.rect(.{ .x = r.x + r.w / 2 - 5, .y = r.y + r.h / 2 - 5, .w = 10, .h = 10 }, t.text_primary, 1, clip);
        },
        .record => |on| {
            e.rect(r, if (on) t.state_record else t.surface_hover, t.radius_sm, clip);
            e.rect(.{ .x = r.x + r.w / 2 - 6, .y = r.y + r.h / 2 - 6, .w = 12, .h = 12 }, if (on) tk.rgba(0, 0, 0, 255) else t.state_record, 6, clip);
        },
        .meter => |pk| {
            e.rect(r, t.surface_inset, 1, clip);
            for (0..2) |ch| {
                const db: f32 = if (pk[ch] <= 1e-6) -120 else 20 * std.math.log10(pk[ch]);
                const u = std.math.clamp((db + 60) / 66, 0, 1);
                const hh = (r.h - 3) / 2;
                e.rect(.{ .x = r.x + 1, .y = r.y + 1 + @as(f32, @floatFromInt(ch)) * (hh + 1), .w = (r.w - 2) * u, .h = hh }, if (db > -6) t.state_warn else t.state_play, 0, clip);
            }
        },
        .eq_curve => |q| {
            e.rect(r, t.surface_inset, t.radius_sm, clip);
            const freqs = [_]f32{ 50, 100, 200, 500, 1000, 2000, 5000, 10000 };
            for (freqs) |f| e.rect(.{ .x = gx(r, f), .y = r.y, .w = 0.5, .h = r.h }, t.line_grid, 0, r);
            var db: f32 = -12;
            while (db <= 12) : (db += 6) e.rect(.{ .x = r.x, .y = gy(r, db), .w = r.w, .h = 0.5 }, if (db == 0) t.line_grid_bar else t.line_grid, 0, r);
            var x = r.x;
            var prev = gy(r, 0);
            const y0 = gy(r, 0);
            while (x < r.x + r.w) : (x += 1) {
                const f = 20 * std.math.pow(f32, 1000, (x - r.x) / r.w);
                var dbv: f32 = 0;
                for (q.bands) |b| if (b.on) {
                    dbv += bell(f, b);
                };
                const y = gy(r, dbv);
                e.rect(.{ .x = x, .y = @min(y, y0), .w = 1, .h = @abs(y - y0) }, tk.withAlpha(t.accent, 40), 0, r);
                e.rect(.{ .x = x - 0.75, .y = @min(prev, y) - 0.75, .w = 1.5, .h = @abs(prev - y) + 1.5 }, t.accent, 0, r);
                prev = y;
            }
            for (q.bands, 0..) |b, i| if (b.on) {
                const hr = Rect{ .x = gx(r, b.freq) - 7, .y = gy(r, b.gain) - 7, .w = 14, .h = 14 };
                if (q.sel != null and q.sel.? == i) e.rect(hr.inset(-2), t.focus_ring, 9, r);
                e.rect(hr, b.color, 7, r);
            };
        },
        .knob => |kv| {
            const d = @min(r.w, r.h);
            const kr = Rect{ .x = r.x + (r.w - d) / 2, .y = r.y + (r.h - d) / 2, .w = d, .h = d };
            e.rect(kr, t.surface_inset, d / 2, clip);
            e.rect(kr.inset(3), t.surface_raised, d / 2, clip);
            // value arc approximated by a fill bar under the knob face (box-model renderer, R4)
            e.rect(.{ .x = kr.x + 4, .y = kr.y + kr.h - 5, .w = (kr.w - 8) * kv.value, .h = 3 }, t.accent, 1, clip);
            const a = (-0.75 + 1.5 * kv.value) * std.math.pi;
            const cx = kr.x + d / 2 + @sin(a) * d * 0.3;
            const cy = kr.y + d / 2 - @cos(a) * d * 0.3;
            e.rect(.{ .x = cx - 2, .y = cy - 2, .w = 4, .h = 4 }, t.text_primary, 2, clip);
        },
        .xy => |p| {
            e.rect(r, t.surface_inset, t.radius_sm, clip);
            e.rect(.{ .x = r.x + p.x * r.w, .y = r.y, .w = 0.5, .h = r.h }, t.line_grid_bar, 0, r);
            e.rect(.{ .x = r.x, .y = r.y + (1 - p.y) * r.h, .w = r.w, .h = 0.5 }, t.line_grid_bar, 0, r);
            e.rect(.{ .x = r.x + p.x * r.w - 6, .y = r.y + (1 - p.y) * r.h - 6, .w = 12, .h = 12 }, t.accent, 6, r);
        },
        .adsr => |env| {
            e.rect(r, t.surface_inset, t.radius_sm, clip);
            const tot = env[0] + env[1] + 0.3 + env[3];
            const xa = r.x + r.w * env[0] / tot;
            const xd = xa + r.w * env[1] / tot;
            const xs = xd + r.w * 0.3 / tot;
            const ys = r.y + (1 - env[2]) * r.h;
            const pts = [_][2]f32{ .{ r.x, r.y + r.h }, .{ xa, r.y + 2 }, .{ xd, ys }, .{ xs, ys }, .{ r.x + r.w, r.y + r.h } };
            for (0..pts.len - 1) |i| {
                const a = pts[i];
                const b = pts[i + 1];
                var x = a[0];
                while (x < b[0]) : (x += 1) {
                    const u = (x - a[0]) / @max(1, b[0] - a[0]);
                    const y = a[1] + (b[1] - a[1]) * u;
                    e.rect(.{ .x = x, .y = y, .w = 1, .h = r.y + r.h - y }, tk.withAlpha(t.modulation, 40), 0, r);
                    e.rect(.{ .x = x, .y = y - 0.75, .w = 1.2, .h = 1.5 }, t.modulation, 0, r);
                }
            }
        },
    }
}
