//! D53 plugin panels on the D55 kit: a ZON file per plugin uid (docs/PLUGIN_PANELS.md) is read
//! into typed structs (`std.zon.parse`), kept in a `Store` that hot-reloads changed files, and
//! built per frame into kit elements. Reflow is ours (the kit has no flex-wrap): sections pack
//! into rows by their natural width, and a section wider than the panel wraps its widgets.
const std = @import("std");
const core = @import("core");
const T = @import("../types.zig");
const tk = @import("../tokens.zig");
const draw = @import("../draw.zig");
const vw = @import("../view.zig");
const wg = @import("widgets.zig");

const Io = std.Io;
const Rect = draw.Rect;
const LK = vw.LK;

// ------------------------------------------------------------------ schema (v1)

pub const Knob = struct { param: u32, label: []const u8 = "" };
pub const Xy = struct { x: u32, y: u32, label: []const u8 = "" };
pub const Adsr = struct { attack: u32, decay: u32, sustain: u32, release: u32, label: []const u8 = "" };
pub const Meter = struct { param: u32, label: []const u8 = "" };
pub const Label = struct { text: []const u8 };
pub const Group = struct { title: []const u8 = "", widgets: []const Widget };
pub const Spacer = struct { w: f32 = 12 };
pub const Widget = union(enum) {
    knob: Knob,
    slider: Knob,
    toggle: Knob,
    menu: Knob,
    xy: Xy,
    curve: Adsr,
    meter: Meter,
    label: Label,
    group: Group,
    spacer: Spacer,
};
pub const Section = struct { title: []const u8 = "", widgets: []const Widget };
pub const Panel = struct {
    plugin: []const u8,
    version: u32 = 1,
    size: [2]f32 = .{ 640, 320 },
    sections: []const Section,
};

/// Kind of a single-parameter widget (what a click/drag does).
pub const Kind = enum { knob, slider, toggle, menu };

pub fn parse(gpa: std.mem.Allocator, src: [:0]const u8, diag: ?*std.zon.parse.Diagnostics) !Panel {
    return std.zon.parse.fromSliceAlloc(Panel, gpa, src, diag, .{});
}

// ------------------------------------------------------------------ store + hot reload

pub const Store = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    io: ?Io = null,
    dir: ?Io.Dir = null,
    /// Last poll (monotonic ns); `poll` stats files at most every `poll_ns`.
    last_poll: u64 = 0,
    poll_ns: u64 = 250 * std.time.ns_per_ms,
    /// Bumped on every (re)load, so views can tell a panel changed.
    generation: u64 = 0,

    pub const Entry = struct {
        uid: []u8,
        /// File name inside `dir` ("" for panels set from memory).
        file: []u8,
        mtime: i96 = 0,
        arena: std.heap.ArenaAllocator,
        panel: ?Panel = null,
        /// Last parse error ("line:col: message"), empty when the panel is valid.
        err: [160]u8 = undefined,
        err_len: usize = 0,
    };

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Store) void {
        for (s.entries.items) |*e| freeEntry(s.gpa, e);
        s.entries.deinit(s.gpa);
        if (s.dir) |*d| d.close(s.io.?);
        s.* = undefined;
    }

    fn freeEntry(gpa: std.mem.Allocator, e: *Entry) void {
        e.arena.deinit();
        gpa.free(e.uid);
        gpa.free(e.file);
    }

    fn find(s: *Store, uid: []const u8) ?*Entry {
        for (s.entries.items) |*e| if (std.mem.eql(u8, e.uid, uid)) return e;
        return null;
    }

    pub fn get(s: *const Store, uid: []const u8) ?*const Panel {
        for (s.entries.items) |*e| if (std.mem.eql(u8, e.uid, uid)) return if (e.panel) |*p| p else null;
        return null;
    }

    pub fn errorOf(s: *const Store, uid: []const u8) []const u8 {
        for (s.entries.items) |*e| if (std.mem.eql(u8, e.uid, uid)) return e.err[0..e.err_len];
        return "";
    }

    fn entry(s: *Store, uid: []const u8, file: []const u8) !*Entry {
        if (s.find(uid)) |e| return e;
        const u = try s.gpa.dupe(u8, uid);
        errdefer s.gpa.free(u);
        const f = try s.gpa.dupe(u8, file);
        errdefer s.gpa.free(f);
        try s.entries.append(s.gpa, .{ .uid = u, .file = f, .arena = .init(s.gpa) });
        return &s.entries.items[s.entries.items.len - 1];
    }

    /// Parse `src` into the entry; on error the previous panel stays (an edit with a typo does
    /// not blank the UI) and the error is kept for MCP/status.
    fn load(s: *Store, e: *Entry, src: [:0]const u8) void {
        var next = std.heap.ArenaAllocator.init(s.gpa);
        var diag: std.zon.parse.Diagnostics = .{}; // allocated from `next` (as the parse)
        if (parse(next.allocator(), src, &diag)) |p| {
            e.arena.deinit();
            e.arena = next;
            e.panel = p;
            e.err_len = 0;
            s.generation += 1;
        } else |err| {
            var w: Io.Writer = .fixed(&e.err);
            var it = diag.iterateErrors();
            if (it.next()) |de| {
                const loc = de.getLocation(&diag);
                w.print("{d}:{d}: ", .{ loc.line + 1, loc.column + 1 }) catch {};
                de.fmtMessage(&diag).format(&w) catch {};
            } else w.print("{s}", .{@errorName(err)}) catch {};
            e.err_len = w.end;
            diag.deinit(next.allocator());
            next.deinit();
        }
    }

    /// A panel from memory (MCP `panel_set`, tests, shipped defaults).
    pub fn set(s: *Store, uid: []const u8, src: [:0]const u8) !void {
        const e = try s.entry(uid, "");
        s.load(e, src);
    }

    /// Watch `dir` (`<uid>.zon` files). Takes ownership of `dir`.
    pub fn watch(s: *Store, io: Io, dir: Io.Dir) void {
        if (s.dir) |*d| d.close(s.io.?);
        s.io = io;
        s.dir = dir;
        s.last_poll = 0;
        s.poll(true);
    }

    /// Pick up new and changed files (D53 hot reload: edits apply on the next frame).
    pub fn poll(s: *Store, force: bool) void {
        if (comptime @import("builtin").cpu.arch.isWasm()) return; // web: panels come from `set` (no folder to watch)
        s.pollDir(force);
    }

    fn pollDir(s: *Store, force: bool) void {
        const io = s.io orelse return;
        const dir = s.dir orelse return;
        const now = monoNs();
        if (!force and now -% s.last_poll < s.poll_ns) return;
        s.last_poll = now;
        var it = dir.iterate();
        while (it.next(io) catch null) |de| {
            if (de.kind != .file or !std.mem.endsWith(u8, de.name, ".zon")) continue;
            const uid = de.name[0 .. de.name.len - 4];
            const st = dir.statFile(io, de.name, .{}) catch continue;
            const e = s.entry(uid, de.name) catch continue;
            if (e.mtime == st.mtime.nanoseconds and (e.panel != null or e.err_len > 0)) continue;
            const src = dir.readFileAllocOptions(io, de.name, s.gpa, .limited(1 << 20), .of(u8), 0) catch continue;
            defer s.gpa.free(src);
            e.mtime = st.mtime.nanoseconds;
            s.load(e, src);
        }
    }
};

extern fn clock_gettime_nsec_np(clock: u32) u64;
fn monoNs() u64 {
    return clock_gettime_nsec_np(8); // CLOCK_UPTIME_RAW
}

// ------------------------------------------------------------------ parameters

fn findParam(prov: ?T.PluginParams, dev: core.Id, param: u32) ?T.PluginParam {
    const p = prov orelse return null;
    const n = p.count(p.ctx, dev);
    var i: u32 = 0;
    while (i < n) : (i += 1) if (p.get(p.ctx, dev, i)) |prm| if (prm.id == param) return prm;
    return null;
}
pub fn paramValue(prov: ?T.PluginParams, dev: core.Id, param: u32) ?f32 {
    return if (findParam(prov, dev, param)) |p| p.value else null;
}
pub fn paramSteps(prov: ?T.PluginParams, dev: core.Id, param: u32) u32 {
    return if (findParam(prov, dev, param)) |p| p.steps else 0;
}

// ------------------------------------------------------------------ build

pub const Ctx = struct {
    dev: core.Id,
    /// MCP id of the device element ("device_panel.device.<id>").
    did: []const u8,
    params: ?T.PluginParams,
    /// Width available for the panel (reflow).
    width: f32,
};

const pad: f32 = 8;
const gap: f32 = 8;

fn cellSize(w: Widget) [2]f32 {
    return switch (w) {
        .knob => .{ 56, 66 },
        .slider => .{ 132, 34 },
        .toggle => .{ 76, 34 },
        .menu => .{ 104, 34 },
        .xy => .{ 96, 110 },
        .curve => .{ 4 * 48 + 3 * 4, 120 },
        .meter => .{ 20, 66 },
        .label => |l| .{ 7 * @as(f32, @floatFromInt(l.text.len)), 14 },
        .group => |g| .{ naturalW(g.widgets), 0 },
        .spacer => |s| .{ s.w, 1 },
    };
}

/// One-row width of a widget list (+ section padding).
fn naturalW(ws: []const Widget) f32 {
    var w: f32 = 2 * pad;
    for (ws, 0..) |x, i| w += cellSize(x)[0] + if (i > 0) gap else 0;
    return w;
}

/// Sections in rows of at most `width`; a section wider than `width` takes a row alone and wraps.
pub fn build(k: *LK, t: *const tk.Tokens, panel: *const Panel, c: Ctx) void {
    k.box(.{ .id = k.fmt("{s}.panel", .{c.did}), .role = "group", .name = panel.plugin, .value = k.fmt("{{\"version\":{d},\"sections\":{d}}}", .{ panel.version, panel.sections.len }), .dir = .column, .gap = gap, .w = .grow, .h = .fit });
    defer k.end();
    var si: usize = 0;
    while (si < panel.sections.len) {
        k.box(.{ .w = .grow, .h = .fit, .gap = gap });
        defer k.end();
        var used: f32 = 0;
        var n: usize = 0;
        while (si < panel.sections.len) : (si += 1) {
            const sw = @min(naturalW(panel.sections[si].widgets), c.width);
            if (n > 0 and used + gap + sw > c.width) break;
            used += sw + if (n > 0) gap else 0;
            n += 1;
            section(k, t, c, panel.sections[si], si, sw);
        }
    }
}

fn section(k: *LK, t: *const tk.Tokens, c: Ctx, s: Section, si: usize, w: f32) void {
    const sid = k.fmt("{s}.panel.{d}", .{ c.did, si });
    k.box(.{ .id = sid, .role = "group", .name = s.title, .dir = .column, .gap = 6, .pad = .all(pad), .w = .fixed, .wv = w, .h = .fit, .bg = t.surface_raised, .radius = t.radius_sm });
    defer k.end();
    if (s.title.len > 0) k.text(s.title, .{ .face = .xs_medium, .color = t.text_secondary });
    widgets(k, t, c, s.widgets, sid, w - 2 * pad);
}

/// Widgets in rows that fit `w` (wrap).
fn widgets(k: *LK, t: *const tk.Tokens, c: Ctx, ws: []const Widget, pid: []const u8, w: f32) void {
    var i: usize = 0;
    while (i < ws.len) {
        k.box(.{ .w = .grow, .h = .fit, .gap = gap });
        defer k.end();
        var used: f32 = 0;
        var n: usize = 0;
        while (i < ws.len) : (i += 1) {
            const cw = @min(cellSize(ws[i])[0], w);
            if (n > 0 and used + gap + cw > w) break;
            used += cw + if (n > 0) gap else 0;
            n += 1;
            widget(k, t, c, ws[i], k.fmt("{s}.{d}", .{ pid, i }), cw);
        }
    }
}

fn valueJson(k: *LK, prm: ?T.PluginParam, param: u32) []const u8 {
    const p = prm orelse return k.fmt("{{\"param\":{d},\"current\":null}}", .{param});
    return k.fmt("{{\"param\":{d},\"current\":{d:.4},\"display\":\"{s}\",\"steps\":{d}}}", .{ param, p.value, p.display, p.steps });
}

fn paramCell(k: *LK, t: *const tk.Tokens, c: Ctx, id: []const u8, kind: Kind, p: Knob, w: f32) void {
    const prm = findParam(c.params, c.dev, p.param);
    const u = if (prm) |x| x.value else 0;
    const name = if (p.label.len > 0) p.label else if (prm) |x| x.name else "";
    const tag: vw.Target = .{ .panel_param = .{ .dev = c.dev, .param = p.param, .kind = kind } };
    const role = switch (kind) {
        .knob => "knob",
        .slider => "slider",
        .toggle => "toggle",
        .menu => "menu",
    };
    const states = if (kind == .toggle) k.fmt(",\"checked\":{}", .{u >= 0.5}) else "";
    const actions = switch (kind) {
        .knob, .slider => "[\"drag\",\"scroll\"]",
        .toggle, .menu => "[\"click\"]",
    };
    k.box(.{ .dir = .column, .gap = 3, .w = .fixed, .wv = w, .h = .fit, .cross = if (kind == .knob) .center else .start });
    defer k.end();
    k.text(name, .{ .face = .micro, .color = t.text_secondary });
    const o: LK.Opts = .{ .id = id, .tag = tag, .role = role, .name = name, .states = states, .value = valueJson(k, prm, p.param), .actions = actions };
    switch (kind) {
        .knob => {
            var oo = o;
            oo.w = .fixed;
            oo.wv = 34;
            oo.h = .fixed;
            oo.hv = 34;
            oo.custom = wg.drawKnob;
            oo.custom_ctx = k.keep(wg.KnobCtx, .{ .t = t, .u = u });
            k.leaf(oo);
        },
        .slider => {
            var oo = o;
            oo.w = .grow;
            oo.h = .fixed;
            oo.hv = 14;
            oo.custom = wg.drawBar;
            oo.custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u });
            k.leaf(oo);
        },
        .toggle, .menu => {
            var oo = o;
            oo.w = .grow;
            oo.h = .fixed;
            oo.hv = 16;
            const label = if (kind == .toggle) (if (u >= 0.5) "On" else "Off") else if (prm) |x| (if (x.display.len > 0) x.display else "-") else "-";
            wg.button(k, t, oo, label, kind == .toggle and u >= 0.5, t.accent);
        },
    }
    if (kind == .knob or kind == .slider) k.text(if (prm) |x| x.display else "-", .{ .face = .micro, .color = t.text_dim });
}

const XyCtx = struct { t: *const tk.Tokens, x: f32, y: f32 };
fn drawXy(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const XyCtx = @ptrCast(@alignCast(ctx));
    e.rect(r, c.t.surface_inset, c.t.radius_sm, clip);
    e.rect(.{ .x = r.x + r.w / 2, .y = r.y, .w = 1, .h = r.h }, c.t.line_grid, 0, clip);
    e.rect(.{ .x = r.x, .y = r.y + r.h / 2, .w = r.w, .h = 1 }, c.t.line_grid, 0, clip);
    const px = r.x + std.math.clamp(c.x, 0, 1) * r.w;
    const py = r.y + (1 - std.math.clamp(c.y, 0, 1)) * r.h;
    e.rect(.{ .x = px - 5, .y = py - 5, .w = 10, .h = 10 }, c.t.accent, 5, clip);
}

const AdsrCtx = struct { t: *const tk.Tokens, a: f32, d: f32, s: f32, r: f32 };
fn drawAdsr(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const AdsrCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    // A / D / R take up to a quarter of the width each, sustain holds for the rest
    const qa = r.w * 0.25 * std.math.clamp(c.a, 0.02, 1);
    const qd = r.w * 0.25 * std.math.clamp(c.d, 0.02, 1);
    const qr = r.w * 0.25 * std.math.clamp(c.r, 0.02, 1);
    const top = r.y + 4;
    const bot = r.y + r.h - 2;
    const sy = bot - (bot - top) * std.math.clamp(c.s, 0, 1);
    const xs = [_]f32{ r.x, r.x + qa, r.x + qa + qd, r.x + r.w - qr, r.x + r.w };
    const ys = [_]f32{ bot, top, sy, sy, bot };
    var x = r.x;
    while (x < r.x + r.w) : (x += 1) {
        var seg: usize = 0;
        while (seg < 3 and x > xs[seg + 1]) seg += 1;
        const span = @max(0.001, xs[seg + 1] - xs[seg]);
        const y = ys[seg] + (ys[seg + 1] - ys[seg]) * std.math.clamp((x - xs[seg]) / span, 0, 1);
        e.rect(.{ .x = x, .y = y, .w = 1, .h = bot - y }, tk.withAlpha(t.accent, 40), 0, clip);
        e.rect(.{ .x = x - 0.5, .y = y - 0.75, .w = 1.5, .h = 1.5 }, t.accent, 0, clip);
    }
}

const MeterCtx = struct { t: *const tk.Tokens, u: f32 };
fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    e.rect(r, c.t.surface_inset, 2, clip);
    const h = r.h * std.math.clamp(c.u, 0, 1);
    e.rect(.{ .x = r.x + 2, .y = r.y + r.h - h, .w = r.w - 4, .h = h }, c.t.meter_stops[0].color, 1, clip);
}

fn widget(k: *LK, t: *const tk.Tokens, c: Ctx, w: Widget, id: []const u8, cw: f32) void {
    switch (w) {
        .knob => |p| paramCell(k, t, c, id, .knob, p, cw),
        .slider => |p| paramCell(k, t, c, id, .slider, p, cw),
        .toggle => |p| paramCell(k, t, c, id, .toggle, p, cw),
        .menu => |p| paramCell(k, t, c, id, .menu, p, cw),
        .xy => |p| {
            const px = findParam(c.params, c.dev, p.x);
            const py = findParam(c.params, c.dev, p.y);
            k.box(.{ .dir = .column, .gap = 3, .w = .fixed, .wv = cw, .h = .fit });
            defer k.end();
            k.text(if (p.label.len > 0) p.label else "XY", .{ .face = .micro, .color = t.text_secondary });
            k.leaf(.{
                .id = id,
                .tag = .{ .panel_xy = .{ .dev = c.dev, .x = p.x, .y = p.y } },
                .role = "xy",
                .name = if (p.label.len > 0) p.label else "XY",
                .value = k.fmt("{{\"x\":{s},\"y\":{s}}}", .{ valueJson(k, px, p.x), valueJson(k, py, p.y) }),
                .actions = "[\"click\",\"drag\"]",
                .w = .grow,
                .h = .fixed,
                .hv = cellSize(w)[1] - 16,
                .custom = drawXy,
                .custom_ctx = k.keep(XyCtx, .{ .t = t, .x = if (px) |q| q.value else 0.5, .y = if (py) |q| q.value else 0.5 }),
            });
        },
        .curve => |p| {
            const v4 = [_]u32{ p.attack, p.decay, p.sustain, p.release };
            var uv: [4]f32 = undefined;
            for (v4, &uv) |prm, *u| u.* = paramValue(c.params, c.dev, prm) orelse 0.5;
            k.box(.{ .id = id, .role = "curve", .name = if (p.label.len > 0) p.label else "Envelope", .value = k.fmt("{{\"attack\":{d},\"decay\":{d},\"sustain\":{d},\"release\":{d}}}", .{ p.attack, p.decay, p.sustain, p.release }), .dir = .column, .gap = 4, .w = .fixed, .wv = cw, .h = .fit });
            defer k.end();
            k.leaf(.{ .w = .grow, .h = .fixed, .hv = 44, .custom = drawAdsr, .custom_ctx = k.keep(AdsrCtx, .{ .t = t, .a = uv[0], .d = uv[1], .s = uv[2], .r = uv[3] }) });
            k.box(.{ .w = .grow, .h = .fit, .gap = 4 });
            defer k.end();
            const names = [_][]const u8{ "A", "D", "S", "R" };
            for (v4, names, 0..) |prm, nm, j| paramCell(k, t, c, k.fmt("{s}.{d}", .{ id, j }), .knob, .{ .param = prm, .label = nm }, 48);
        },
        .meter => |p| {
            k.box(.{ .dir = .column, .gap = 3, .w = .fixed, .wv = cw, .h = .fit, .cross = .center });
            defer k.end();
            k.text(if (p.label.len > 0) p.label else " ", .{ .face = .micro, .color = t.text_secondary });
            const prm = findParam(c.params, c.dev, p.param);
            k.leaf(.{ .id = id, .role = "meter", .name = if (p.label.len > 0) p.label else "Meter", .value = valueJson(k, prm, p.param), .w = .fixed, .wv = 10, .h = .fixed, .hv = 46, .custom = drawMeter, .custom_ctx = k.keep(MeterCtx, .{ .t = t, .u = if (prm) |q| q.value else 0 }) });
        },
        .label => |l| k.textOpts(l.text, .{ .face = .xs_medium, .color = t.text_secondary, .wrap = true }, .{ .id = id, .role = "label", .name = l.text, .w = .fixed, .wv = cw }),
        .group => |g| {
            k.box(.{ .id = id, .role = "group", .name = g.title, .dir = .column, .gap = 4, .pad = .all(4), .w = .fixed, .wv = cw, .h = .fit, .border = t.line_divider, .border_w = 1, .radius = t.radius_sm });
            defer k.end();
            if (g.title.len > 0) k.text(g.title, .{ .face = .micro, .color = t.text_dim });
            widgets(k, t, c, g.widgets, id, cw - 8);
        },
        .spacer => |s| k.leaf(.{ .w = .fixed, .wv = @min(s.w, cw), .h = .fixed, .hv = 1 }),
    }
}

/// Starter ZON from a parameter list ("Save as panel", MCP `panel_suggest`): params grouped into
/// sections by the name prefix before the first space or '_', knobs for continuous params,
/// menus for stepped ones, toggles for 2-step ones.
pub fn suggest(w: *Io.Writer, uid: []const u8, prov: T.PluginParams, dev: core.Id) !void {
    try w.print(".{{\n    .plugin = \"{s}\",\n    .version = 1,\n    .size = .{{ 640, 320 }},\n    .sections = .{{\n", .{uid});
    const n = prov.count(prov.ctx, dev);
    var i: u32 = 0;
    var cur: []const u8 = "";
    var open = false;
    while (i < n) : (i += 1) {
        const p = prov.get(prov.ctx, dev, i) orelse continue;
        const cut = std.mem.indexOfAny(u8, p.name, " _") orelse p.name.len;
        const prefix = p.name[0..cut];
        if (!open or !std.mem.eql(u8, prefix, cur)) {
            if (open) try w.writeAll("        } },\n");
            try w.print("        .{{ .title = \"{s}\", .widgets = .{{\n", .{prefix});
            cur = prefix;
            open = true;
        }
        const kind = if (p.steps == 2) "toggle" else if (p.steps > 2) "menu" else "knob";
        try w.print("            .{{ .{s} = .{{ .param = {d}, .label = \"{s}\" }} }},\n", .{ kind, p.id, p.name });
    }
    if (open) try w.writeAll("        } },\n");
    try w.writeAll("    },\n}\n");
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// The example from docs/PLUGIN_PANELS.md (D53).
pub const example: [:0]const u8 =
    \\.{
    \\    .plugin = "com.xfer.serum2",
    \\    .version = 1,
    \\    .size = .{ 640, 320 },
    \\    .sections = .{
    \\        .{ .title = "Filter", .widgets = .{
    \\            .{ .knob = .{ .param = 412, .label = "Cutoff" } },
    \\            .{ .knob = .{ .param = 413, .label = "Res" } },
    \\            .{ .xy = .{ .x = 412, .y = 413 } },
    \\        } },
    \\        .{ .title = "Env", .widgets = .{
    \\            .{ .curve = .{ .attack = 101, .decay = 102, .sustain = 103, .release = 104 } },
    \\        } },
    \\        .{ .title = "Out", .widgets = .{
    \\            .{ .slider = .{ .param = 7, .label = "Gain" } },
    \\            .{ .toggle = .{ .param = 8, .label = "Mono" } },
    \\            .{ .menu = .{ .param = 9, .label = "Mode" } },
    \\            .{ .group = .{ .title = "Out", .widgets = .{ .{ .meter = .{ .param = 10 } }, .{ .spacer = .{} }, .{ .label = .{ .text = "dB" } } } } },
    \\        } },
    \\    },
    \\}
;

test "ZON panel: parse every widget kind, errors keep the previous panel with a line number" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    try s.set("com.xfer.serum2", example);
    const p = s.get("com.xfer.serum2").?;
    try testing.expectEqual(@as(usize, 3), p.sections.len);
    try testing.expectEqual(@as(u32, 413), p.sections[0].widgets[1].knob.param);
    try testing.expectEqual(@as(usize, 3), p.sections[2].widgets[3].group.widgets.len);
    const gen = s.generation;
    try s.set("com.xfer.serum2", ".{ .plugin = \"x\",\n .sections = .{ .{ .widgets = .{ .{ .knobb = .{} } } } } }");
    try testing.expectEqual(gen, s.generation);
    try testing.expect(s.get("com.xfer.serum2") != null); // previous panel kept
    try testing.expect(std.mem.startsWith(u8, s.errorOf("com.xfer.serum2"), "2:"));
}

test "ZON panel: hot reload picks up new and edited files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "com.test.a.zon", .data = ".{ .plugin = \"com.test.a\", .sections = .{ .{ .title = \"One\", .widgets = .{} } } }" });
    var s = Store.init(testing.allocator);
    defer s.deinit();
    s.watch(io, try tmp.dir.openDir(io, ".", .{ .iterate = true }));
    try testing.expectEqualStrings("One", s.get("com.test.a").?.sections[0].title);
    // edit: bump mtime explicitly (filesystems with coarse mtime would otherwise hide the edit)
    try tmp.dir.writeFile(io, .{ .sub_path = "com.test.a.zon", .data = ".{ .plugin = \"com.test.a\", .sections = .{ .{ .title = \"Two\", .widgets = .{} }, .{ .widgets = .{} } } }" });
    s.entries.items[0].mtime -= 1;
    s.poll(true);
    try testing.expectEqualStrings("Two", s.get("com.test.a").?.sections[0].title);
    try testing.expectEqual(@as(usize, 2), s.get("com.test.a").?.sections.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "com.test.b.zon", .data = ".{ .plugin = \"com.test.b\", .sections = .{} }" });
    s.poll(true);
    try testing.expect(s.get("com.test.b") != null);
}
