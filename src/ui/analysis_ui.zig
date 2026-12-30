//! D79 analysis devices: vectorscope / goniometer (Lissajous dots, polar, phosphor trail), phase
//! correlation, spectrum + spectrogram, loudness (LUFS M/S/I, LRA, true peak) and stereo width.
//! One body for the rack and the full editor area (D67: the same body fills a bigger rect).
//! Controls are the standard fx parameter rows (same hit targets, hover/press states, MCP ids,
//! commands as every other device); the display is one themed leaf that reads the look through
//! skin.zig, so it is native in Classic, Console, Terminal, Field, Minimal and 3die alike.
//! Data comes from `Status.analysis` (the app analyses each device's pass-through tap).
//! D36: no animation; the display is live data.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const pui = @import("params_ui.zig");
const skin = @import("skin.zig");
const prim = @import("prim.zig");
const types = @import("types.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Rgba = tk.Rgba;
const F = core.fx;
const AV = types.AnalysisView;

const param_col_w: f32 = 210;
const row_h: f32 = 18;

fn viewOf(v: *const View, dev: core.Id) ?*const AV {
    for (v.status.analysis) |*a| if (a.dev == dev) return a;
    return null;
}

const Ctx = struct {
    t: *const tk.Tokens,
    kind: core.project.DeviceKind,
    av: ?*const AV,
    fx: [8]f32,
    neon: Rgba,
    bypass: bool,
};

fn finite(x: f32) bool {
    return std.math.isFinite(x);
}

fn fmtDb(buf: []u8, x: f32, prec: u8) []const u8 {
    if (!finite(x)) return "--";
    return switch (prec) {
        0 => std.fmt.bufPrint(buf, "{d:.0}", .{x}) catch "--",
        2 => std.fmt.bufPrint(buf, "{d:.2}", .{x}) catch "--",
        else => std.fmt.bufPrint(buf, "{d:.1}", .{x}) catch "--",
    };
}

/// MCP value of the display node: the numbers a test or an agent wants.
fn displayValue(k: anytype, kind: core.project.DeviceKind, av: ?*const AV) []const u8 {
    const a = av orelse return "{\"live\":false}";
    return switch (kind) {
        .loudness => k.fmt("{{\"live\":{},\"momentary\":{d:.2},\"short_term\":{d:.2},\"integrated\":{d:.2},\"range\":{d:.2},\"true_peak_l\":{d:.2},\"true_peak_r\":{d:.2}}}", .{ a.live, nz(a.momentary), nz(a.short_term), nz(a.integrated), fin(a.range), nz(a.true_peak[0]), nz(a.true_peak[1]) }),
        .spectrum => blk: {
            var pk: usize = 0;
            for (a.spec_db, 0..) |x, i| if (x > a.spec_db[pk]) {
                pk = i;
            };
            const hz = 20 * std.math.pow(f32, 1000, (@as(f32, @floatFromInt(pk)) + 0.5) / types.analysis_bins);
            break :blk k.fmt("{{\"live\":{},\"peak_hz\":{d:.0},\"peak_db\":{d:.1},\"width_bands\":[{d:.3},{d:.3},{d:.3}]}}", .{ a.live, hz, nz(a.spec_db[pk]), fin(a.band_width[0]), fin(a.band_width[1]), fin(a.band_width[2]) });
        },
        else => k.fmt("{{\"live\":{},\"correlation\":{d:.3},\"width\":{d:.3},\"balance\":{d:.3},\"points\":{d},\"width_bands\":[{d:.3},{d:.3},{d:.3}]}}", .{ a.live, fin(a.corr), fin(a.width), fin(a.balance), a.n_pts, fin(a.band_width[0]), fin(a.band_width[1]), fin(a.band_width[2]) }),
    };
}
fn nz(x: f32) f32 {
    return if (finite(x)) x else -200;
}

/// 0 for a non-finite reading. JSON has no inf/NaN: a silent input made Loudness write
/// "range":-inf and ui_get_tree stopped parsing for the whole window (polish-2).
fn fin(x: f32) f32 {
    return if (finite(x)) x else 0;
}

pub fn body(v: *View, L: Layout, p: *const core.Project, tr: *const core.Track, dev: *const core.Device, did: []const u8) void {
    _ = p;
    _ = tr;
    const t = &v.tok;
    const k = &v.lk;
    const kind = core.project.fxKind(dev.kind) orelse return;
    const ss = F.specs(kind);
    const framed = skin.framed(t);
    const neon = t.look.neon(.analyzer);
    const av = viewOf(v, dev.id);
    // header: name + the headline number
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 8, .cross = .center });
        defer k.end();
        k.text(@import("fx_ui.zig").kindName(dev.kind), .{ .face = .sm, .color = if (framed) 0 else t.text_primary });
        k.leaf(.{ .w = .grow });
        var b: [48]u8 = undefined;
        const head: []const u8 = if (av) |a| switch (dev.kind) {
            .loudness => blk: {
                var x: [16]u8 = undefined;
                break :blk std.fmt.bufPrint(&b, "I {s} LUFS", .{fmtDb(&x, a.integrated, 1)}) catch "";
            },
            .correlation, .scope => std.fmt.bufPrint(&b, "corr {d:.2}", .{a.corr}) catch "",
            .width => std.fmt.bufPrint(&b, "width {d:.0} %", .{a.width * 100}) catch "",
            else => "",
        } else "no signal";
        k.text(k.fmt("{s}", .{head}), .{ .face = .micro, .color = t.text_dim });
    }
    const avail_h = @max(40, L.panel.h - Layout.panel_title_h - 26);
    k.box(.{ .w = .grow, .h = .fixed, .hv = avail_h, .gap = 8, .clip = true });
    defer k.end();
    // parameter column: the standard fx rows (name · bar · value)
    {
        k.box(.{ .w = .fixed, .wv = param_col_w, .h = .grow, .dir = .column });
        defer k.end();
        for (ss, 0..) |s, i| {
            const x = dev.fx[i];
            const addr: core.ParamAddr = .{ .owner = dev.id, .param = @intCast(i) };
            const u = if (pui.live(v, addr)) |lv| lv.value else F.toNorm(s, x);
            var buf: [32]u8 = undefined;
            const disp = F.format(kind, i, x, &buf);
            k.box(.{ .w = .grow, .h = .fixed, .hv = row_h, .gap = 4, .cross = .center });
            defer k.end();
            k.box(.{ .w = .fixed, .wv = 74, .h = .fixed, .hv = row_h - 3, .clip = true, .cross = .center });
            k.text(s.name, .{ .face = .micro, .color = t.text_secondary });
            k.end();
            k.leaf(.{
                .id = k.fmt("{s}.param.{d}", .{ did, i }),
                .tag = .{ .fx_param = .{ .dev = dev.id, .param = @intCast(i) } },
                .role = "slider",
                .name = s.name,
                .value = k.fmt("{{\"current\":{d:.4},\"real\":{d:.4},\"min\":{d},\"max\":{d},\"unit\":\"{s}\",\"display\":\"{s}\"}}", .{ u, x, s.min, s.max, s.unit, disp }),
                .actions = "[\"click\",\"drag\",\"scroll\",\"double_click\"]",
                .w = .fixed,
                .wv = 64,
                .h = .fixed,
                .hv = row_h - 6,
                .custom = wg.drawBar,
                .custom_ctx = k.keep(wg.BarCtx, .{ .t = t, .u = u, .color = neon }),
            });
            k.textOpts(k.fmt("{s}", .{disp}), .{ .face = .micro, .color = t.text_dim }, .{ .value_of = .{ .fx_param = .{ .dev = dev.id, .param = @intCast(i) } } });
        }
        // D178 Loudness Assistant: 1-click True-Peak-safe Apply Gain button
        if (dev.kind == .loudness) {
            const target_lufs = dev.fx[F.loud.target];
            const i_val = if (av) |a| a.integrated else -std.math.inf(f32);
            const tp_max = if (av) |a| @max(a.true_peak[0], a.true_peak[1]) else -std.math.inf(f32);
            const ready = av != null and av.?.live and finite(i_val);
            const raw_delta = if (ready) target_lufs - i_val else 0;
            const safe_delta = if (ready and finite(tp_max)) @min(raw_delta, -1.0 - tp_max) else raw_delta;
            const lbl = if (!ready)
                "Apply Gain (no signal)"
            else if (@abs(safe_delta) < 0.25)
                "On Target"
            else
                k.fmt("Apply {s}{d:.1} dB", .{ if (safe_delta >= 0) "+" else "", safe_delta });
            k.leaf(.{ .w = .fixed, .wv = 1, .h = .fixed, .hv = 4 });
            wg.button(k, t, vw.LK.Opts{
                .id = k.fmt("{s}.apply_gain", .{did}),
                .tag = .{ .loud_apply = dev.id },
                .role = "button",
                .name = "Apply Gain",
                .value = lbl,
                .actions = "[\"click\"]",
                .w = .grow,
                .h = .fixed,
                .hv = 20,
            }, lbl, ready and @abs(safe_delta) >= 0.25, neon);
        }
    }
    var c: Ctx = .{ .t = t, .kind = dev.kind, .av = av, .fx = undefined, .neon = neon, .bypass = dev.bypass };
    for (&c.fx, 0..) |*f, i| f.* = dev.fx[i];
    k.leaf(.{
        .id = k.fmt("{s}.display", .{did}),
        .role = "meter",
        .name = @import("fx_ui.zig").kindName(dev.kind),
        .value = displayValue(k, dev.kind, av),
        .w = .grow,
        .h = .grow,
        .custom = drawDisplay,
        .custom_ctx = k.keep(Ctx, c),
    });
}

pub fn applyLoudnessGain(v: *View, p: *const core.Project, dev_id: core.Id) void {
    const loc = p.findDevice(dev_id) orelse return;
    const tr = &p.tracks.items[loc.track];
    const dev = &tr.devices.items[loc.device];
    if (dev.kind != .loudness) return;
    const av = viewOf(v, dev_id) orelse return;
    if (!av.live or !finite(av.integrated)) return;
    const target_lufs = dev.fx[F.loud.target];
    const tp_max = @max(av.true_peak[0], av.true_peak[1]);
    const raw_delta = target_lufs - av.integrated;
    const safe_delta = if (finite(tp_max)) @min(raw_delta, -1.0 - tp_max) else raw_delta;
    if (!finite(safe_delta) or @abs(safe_delta) < 0.05) return;
    const next_db = std.math.clamp(tr.gain_db + safe_delta, -60.0, 12.0);
    v.edit(.{ .set_track_gain = .{ .track = tr.id, .db = next_db } }, 0);
}

// ------------------------------------------------------------------ drawing

fn drawDisplay(ctx: ?*const anyopaque, e: *Emitter, r: Rect, clip: Rect) void {
    const c: *const Ctx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    const W = skin.well(t, c.neon);
    skin.wellRect(e, t, r, W, clip);
    const in = r.inset(6);
    const cl = in.intersect(clip);
    switch (c.kind) {
        .scope => scope(c, e, in, W, cl),
        .correlation => correlation(c, e, in, W, cl),
        .spectrum => spectrum(c, e, in, W, cl),
        .loudness => loudness(c, e, in, W, cl),
        .width => width(c, e, in, W, cl),
        else => {},
    }
    if (c.av == null or !c.av.?.live) {
        // centred on a plate of the well colour in the visible part of the well, short when
        // the long hint does not fit: at the top-left it overprinted the scope's L/M/S letters
        // and the correlation number, and was cut mid-word in narrow devices (polish-2)
        const vis = in.intersect(cl);
        if (vis.w > 24 and vis.h > 16) {
            const long = "no signal · play audio through this track";
            const s = if (e.measure(.micro, long) + 12 <= vis.w) long else "no signal";
            const tw = @min(e.measure(.micro, s), vis.w - 12);
            const plate = Rect{ .x = vis.x + (vis.w - tw) / 2 - 4, .y = vis.y + vis.h / 2 - 8, .w = tw + 8, .h = 14 };
            e.rect(plate, tk.withAlpha(W.bg, 230), 2, cl);
            vw.textFit(e, .micro, s, plate.x + 4, plate.y + 10, W.label, tw, cl);
        }
    }
}

fn dot(e: *Emitter, x: f32, y: f32, d: f32, color: Rgba, glow: f32, clip: Rect) void {
    prim.shape(e, .{ .x = x - d / 2, .y = y - d / 2, .w = d, .h = d }, color, .{ .corner = @splat(.round), .size = @splat(d / 2), .glow = glow }, clip);
}

fn hline(e: *Emitter, x: f32, y: f32, w: f32, c: Rgba, clip: Rect) void {
    e.rect(.{ .x = x, .y = y, .w = w, .h = 1 }, c, 0, clip);
}
fn vline(e: *Emitter, x: f32, y: f32, h: f32, c: Rgba, clip: Rect) void {
    e.rect(.{ .x = x, .y = y, .w = 1, .h = h }, c, 0, clip);
}

/// A centred −1..+1 bar with a needle; negative half in the warn colour.
fn corrBar(t: *const tk.Tokens, e: *Emitter, r: Rect, v: f32, W: skin.Well, color: Rgba, clip: Rect) void {
    e.rect(r, tk.withAlpha(W.grid, 160), 0, clip);
    const mid = r.x + r.w / 2;
    const x = mid + std.math.clamp(v, -1, 1) * r.w / 2;
    const col = if (v < 0) t.state_warn else color;
    if (t.look.control.meter == .led) {
        prim.ledBar(e, .{ .x = @min(mid, x), .y = r.y, .w = @abs(x - mid), .h = r.h }, 1, col, .{ .cell = @max(1.5, t.look.control.segment), .gap = t.look.control.gap, .off = 0, .vertical = false }, clip, null);
    } else e.rect(.{ .x = @min(mid, x), .y = r.y, .w = @abs(x - mid), .h = r.h }, tk.withAlpha(col, 170), 0, clip);
    vline(e, mid, r.y - 2, r.h + 4, W.label, clip);
    e.rect(.{ .x = x - 1, .y = r.y - 3, .w = 2, .h = r.h + 6 }, W.curve, 0, clip);
    e.text(.micro, "-1", r.x, r.y + r.h + 10, W.label, clip);
    e.text(.micro, "0", mid - 3, r.y + r.h + 10, W.label, clip);
    e.text(.micro, "+1", r.x + r.w - 12, r.y + r.h + 10, W.label, clip);
}

fn bigNumber(t: *const tk.Tokens, e: *Emitter, x: f32, y: f32, h: f32, s: []const u8, color: Rgba, clip: Rect) f32 {
    return skin.readout(e, t, x, y, h, s, color, clip);
}

fn scope(c: *const Ctx, e: *Emitter, r_in: Rect, W: skin.Well, clip: Rect) void {
    const t = c.t;
    const style: u8 = @intFromFloat(std.math.clamp(c.fx[F.scope.style], 0, 2));
    // square plot, correlation bar below
    const bar_h: f32 = 22;
    const side = @max(10, @min(r_in.w, r_in.h - bar_h - 6));
    const sq: Rect = .{ .x = r_in.x + (r_in.w - side) / 2, .y = r_in.y, .w = side, .h = side };
    const cx = sq.x + side / 2;
    const polar = style == 1;
    const cy = if (polar) sq.y + side * 0.92 else sq.y + side / 2;
    const rad = if (polar) side * 0.88 else side / 2;
    // graticule: circle, M / S axes, L / R diagonals
    const g = W.grid;
    if (polar) {
        prim.arc(e, cx, cy, rad, 1.5 * std.math.pi, 2.5 * std.math.pi, g, .{ .thickness = 1 }, clip);
        prim.arc(e, cx, cy, rad * 0.5, 1.5 * std.math.pi, 2.5 * std.math.pi, g, .{ .thickness = 1 }, clip);
        hline(e, cx - rad, cy, rad * 2, g, clip);
    } else {
        prim.arc(e, cx, cy, rad, 0, 2 * std.math.pi, g, .{ .thickness = 1 }, clip);
        prim.arc(e, cx, cy, rad * 0.5, 0, 2 * std.math.pi, g, .{ .thickness = 1 }, clip);
        hline(e, sq.x, cy, side, g, clip);
    }
    vline(e, cx, if (polar) cy - rad else sq.y, if (polar) rad else side, g, clip);
    // L / R diagonals as dotted lines
    var i: f32 = 0;
    while (i < 1) : (i += 0.04) {
        const d = rad * i * std.math.sqrt1_2;
        dot(e, cx - d, cy - d, 1.2, g, 0, clip);
        dot(e, cx + d, cy - d, 1.2, g, 0, clip);
        if (!polar) {
            dot(e, cx - d, cy + d, 1.2, g, 0, clip);
            dot(e, cx + d, cy + d, 1.2, g, 0, clip);
        }
    }
    e.text(.micro, "L", cx - rad * 0.74 - 6, cy - rad * 0.74, W.label, clip);
    e.text(.micro, "R", cx + rad * 0.74 + 2, cy - rad * 0.74, W.label, clip);
    e.text(.micro, "M", cx + 3, (if (polar) cy - rad else sq.y) + 9, W.label, clip);
    if (!polar) e.text(.micro, "S", sq.x + 2, cy - 3, W.label, clip);
    // the points (Persistence 20..2000 ms shapes both DSP retention and phosphor alpha curve)
    if (c.av) |a| if (a.live and !c.bypass) {
        const n: usize = a.n_pts;
        const gl = t.look.glowOf(3);
        const pers_ms = std.math.clamp(c.fx[F.scope.persistence], 20, 2000);
        const pers_norm = @log(pers_ms / 20.0) / @log(100.0); // 0 at 20 ms, 1 at 2000 ms
        const fade_exp: f32 = 2.6 - 2.0 * pers_norm; // steeper fade at short persistence, rich glow at long
        var prev: ?[2]f32 = null;
        for (0..n) |k| {
            const age = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(@max(1, n)));
            const w_age = std.math.pow(f32, age, fade_exp);
            const l = a.pts_l[k];
            const r = a.pts_r[k];
            const p = if (polar) polarPt(l, r) else lissajous(l, r);
            const x = cx + p[0] * rad;
            const y = cy - p[1] * rad;
            switch (style) {
                2 => { // phosphor trail: interpolated dots fading with age, brightest at the head
                    if (prev) |q| {
                        const dx = x - q[0];
                        const dy = y - q[1];
                        const steps: usize = @intFromFloat(std.math.clamp(@sqrt(dx * dx + dy * dy) / 1.5, 1, 12));
                        for (0..steps) |s| {
                            const f = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps));
                            dot(e, q[0] + dx * f, q[1] + dy * f, 1.4, tk.withAlpha(W.data, @intFromFloat(25 + 210 * w_age)), if (k + 8 > n) gl else 0, clip);
                        }
                    }
                    prev = .{ x, y };
                },
                else => dot(e, x, y, 1.8, tk.withAlpha(W.data, @intFromFloat(45 + 200 * w_age)), if (k + 24 > n) gl else 0, clip),
            }
        }
    };
    const br: Rect = .{ .x = sq.x, .y = sq.y + side + 6, .w = side, .h = 6 };
    corrBar(t, e, br, if (c.av) |a| a.corr else 0, W, c.neon, clip);
}

fn lissajous(l: f32, r: f32) [2]f32 {
    const k = std.math.sqrt1_2;
    return .{ std.math.clamp((r - l) * k, -1.2, 1.2), std.math.clamp((l + r) * k, -1.2, 1.2) };
}
fn polarPt(l: f32, r: f32) [2]f32 {
    var p = lissajous(l, r);
    if (p[1] < 0) p = .{ -p[0], -p[1] };
    return p;
}

fn correlation(c: *const Ctx, e: *Emitter, r: Rect, W: skin.Well, clip: Rect) void {
    const t = c.t;
    const a = c.av;
    const v = if (a) |x| x.corr else 0;
    var b: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d:.2}", .{v}) catch "";
    const rh = @min(34, r.h * 0.3);
    _ = bigNumber(t, e, r.x, r.y, rh, s, if (v < 0) t.state_warn else c.neon, clip);
    vw.textFit(e, .micro, "PHASE CORRELATION", r.x + 2, r.y + rh + 12, W.label, r.w - 4, clip);
    const bar: Rect = .{ .x = r.x, .y = r.y + rh + 22, .w = r.w, .h = 10 };
    corrBar(t, e, bar, v, W, c.neon, clip);
    // history: newest at the right, centred on 0
    const hr: Rect = .{ .x = r.x, .y = bar.y + 30, .w = r.w, .h = @max(10, r.y + r.h - bar.y - 30) };
    hline(e, hr.x, hr.y + hr.h / 2, hr.w, W.grid, clip);
    hline(e, hr.x, hr.y, hr.w, tk.withAlpha(W.grid, 120), clip);
    if (a) |x| if (x.corr_hist.len > 1) {
        const secs = std.math.clamp(c.fx[F.correlation.hold], 2, 30);
        const n: usize = @min(x.corr_hist.len, @as(usize, @intFromFloat(secs * 60)));
        var ys: [types.analysis_hist]f32 = undefined;
        for (0..n) |i| {
            const idx = (x.hist_head + x.corr_hist.len - n + i) % x.corr_hist.len;
            ys[i] = 0.5 - x.corr_hist[idx] * 0.5;
        }
        skin.curve(e, t, hr, ys[0..n], W.curve, t.look.viz.curve, clip);
    };
}

fn spectrum(c: *const Ctx, e: *Emitter, r: Rect, W: skin.Well, clip: Rect) void {
    const t = c.t;
    const view: u8 = @intFromFloat(std.math.clamp(c.fx[F.spectrum.view], 0, 2));
    const range = std.math.clamp(c.fx[F.spectrum.range], 30, 120);
    const top_h = switch (view) {
        0 => r.h,
        1 => 0,
        else => r.h * 0.55,
    };
    const sp: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = top_h };
    const sg: Rect = .{ .x = r.x, .y = r.y + top_h + (if (view == 2) @as(f32, 6) else 0), .w = r.w, .h = r.h - top_h - (if (view == 2) @as(f32, 6) else 0) };
    // frequency grid (log 20 Hz … 20 kHz)
    const marks = [_]f32{ 50, 100, 200, 500, 1000, 2000, 5000, 10000 };
    for (marks) |hz| {
        const x = r.x + std.math.log10(hz / 20) / 3 * r.w;
        vline(e, x, r.y, r.h, tk.withAlpha(W.grid, 200), clip);
        var b: [8]u8 = undefined;
        const s = if (hz >= 1000) std.fmt.bufPrint(&b, "{d}k", .{@as(u32, @intFromFloat(hz / 1000))}) catch "" else std.fmt.bufPrint(&b, "{d}", .{@as(u32, @intFromFloat(hz))}) catch "";
        e.text(.micro, s, x + 2, r.y + r.h - 3, W.label, clip);
    }
    if (top_h > 8) {
        var d: f32 = 0;
        while (d > -range) : (d -= 12) hline(e, sp.x, sp.y + (-d / range) * sp.h, sp.w, tk.withAlpha(W.grid, 120), clip);
        if (c.av) |a| if (a.live) {
            var ys: [types.analysis_bins]f32 = undefined;
            var pk: [types.analysis_bins]f32 = undefined;
            for (&ys, &pk, a.spec_db, a.peak_db) |*y, *q, v, pv| {
                y.* = std.math.clamp(-v / range, 0, 1);
                q.* = std.math.clamp(-pv / range, 0, 1);
            }
            const st = if (t.look.viz.spectrum == .line) lkTerrain() else t.look.viz.spectrum;
            skin.data(e, t, sp, &ys, if (W.field) tk.withAlpha(W.data, 200) else W.data, st, t.look.viz.cell, clip);
            prim.plot(e, sp, &pk, tk.withAlpha(W.curve, 150), .{ .width = 1 }, clip);
        };
    }
    if (sg.h > 8) if (c.av) |a| if (a.spectro.len == types.analysis_rows * types.analysis_bins) {
        // newest row at the top; cells aggregate rows / bins so the instance count stays small
        const cols: usize = @min(types.analysis_bins, @max(16, @as(usize, @intFromFloat(sg.w / 4))));
        const rows: usize = @min(types.analysis_rows, @max(8, @as(usize, @intFromFloat(sg.h / 4))));
        const cw = sg.w / @as(f32, @floatFromInt(cols));
        const ch = sg.h / @as(f32, @floatFromInt(rows));
        for (0..rows) |ri| {
            const r0 = ri * types.analysis_rows / rows;
            const r1 = @max(r0 + 1, (ri + 1) * types.analysis_rows / rows);
            for (0..cols) |ci| {
                const b0 = ci * types.analysis_bins / cols;
                const b1 = @max(b0 + 1, (ci + 1) * types.analysis_bins / cols);
                var m: u8 = 0;
                for (r0..r1) |rr| {
                    const row = (a.spectro_head + types.analysis_rows - 1 - rr) % types.analysis_rows;
                    for (b0..b1) |bb| m = @max(m, a.spectro[row * types.analysis_bins + bb]);
                }
                if (m < 24) continue;
                const u = @as(f32, @floatFromInt(m)) / 255;
                const col = if (u > 0.85) t.look.die.hot else c.neon;
                const cell: Rect = .{ .x = sg.x + @as(f32, @floatFromInt(ci)) * cw, .y = sg.y + @as(f32, @floatFromInt(ri)) * ch, .w = @max(1, cw - 0.5), .h = @max(1, ch - 0.5) };
                e.rect(cell, tk.withAlpha(if (W.field) W.data else col, @intFromFloat(std.math.clamp(std.math.pow(f32, u, 0.7) * 255, 0, 255))), 0, clip);
            }
        }
    };
}
fn lkTerrain() @import("look.zig").VizStyle {
    return .terrain;
}

fn loudness(c: *const Ctx, e: *Emitter, r: Rect, W: skin.Well, clip: Rect) void {
    const t = c.t;
    const a = c.av;
    const target = c.fx[F.loud.target];
    const plus18 = c.fx[F.loud.scale] >= 0.5;
    // left: M and S bars on the EBU scale (0 LU = target)
    const bars_w: f32 = @min(90, r.w * 0.25);
    const top_lu: f32 = if (plus18) 18 else 9;
    const bot_lu: f32 = if (plus18) -36 else -18;
    const scale_h = r.h - 14;
    const yOf = struct {
        fn f(lu: f32, rr: Rect, hh: f32, top: f32, bot: f32) f32 {
            return rr.y + (top - std.math.clamp(lu, bot, top)) / (top - bot) * hh;
        }
    }.f;
    var lu: f32 = top_lu;
    while (lu >= bot_lu) : (lu -= 3) {
        const y = yOf(lu, r, scale_h, top_lu, bot_lu);
        hline(e, r.x, y, bars_w, tk.withAlpha(W.grid, if (lu == 0) 255 else 120), clip);
        if (@mod(lu, 9) == 0) {
            var b: [8]u8 = undefined;
            e.text(.micro, std.fmt.bufPrint(&b, "{d}", .{@as(i32, @intFromFloat(lu))}) catch "", r.x + bars_w + 2, y + 3, W.label, clip);
        }
    }
    const vals = [2]f32{ if (a) |x| x.momentary else -std.math.inf(f32), if (a) |x| x.short_term else -std.math.inf(f32) };
    for (vals, 0..) |val, i| {
        const bx = r.x + 4 + @as(f32, @floatFromInt(i)) * (bars_w / 2);
        const bw = bars_w / 2 - 8;
        const y0 = yOf(bot_lu, r, scale_h, top_lu, bot_lu);
        if (finite(val)) {
            const y = yOf(val - target, r, scale_h, top_lu, bot_lu);
            const col = if (val - target > 1) t.look.die.hot else c.neon;
            if (t.look.control.meter == .led) {
                prim.ledBar(e, .{ .x = bx, .y = y, .w = bw, .h = y0 - y }, 1, col, .{ .cell = @max(1.5, t.look.control.segment), .gap = t.look.control.gap, .vertical = true, .off = 0 }, clip, null);
            } else e.rect(.{ .x = bx, .y = y, .w = bw, .h = y0 - y }, tk.withAlpha(col, 200), 0, clip);
        }
        e.text(.micro, if (i == 0) "M" else "S", bx + bw / 2 - 3, r.y + r.h, W.label, clip);
    }
    // right: readouts
    const rx = r.x + bars_w + 26;
    const rw = r.x + r.w - rx;
    if (rw < 40) return;
    const big = std.math.clamp(r.h * 0.2, 14, 44);
    var b: [16]u8 = undefined;
    const i_val = if (a) |x| x.integrated else -std.math.inf(f32);
    const tp_max = if (a) |x| @max(x.true_peak[0], x.true_peak[1]) else -std.math.inf(f32);
    e.text(.micro, "INTEGRATED  LUFS", rx, r.y + 9, W.label, clip);
    if (finite(i_val) and rw >= 140) {
        const raw_delta = target - i_val;
        const safe_delta = if (finite(tp_max)) @min(raw_delta, -1.0 - tp_max) else raw_delta;
        var ab: [40]u8 = undefined;
        const assist_txt = if (@abs(raw_delta) < 0.4)
            "ON TARGET"
        else if (finite(tp_max) and raw_delta > safe_delta + 0.3)
            std.fmt.bufPrint(&ab, "TARGET {s}{d:.1} dB (TP {s}{d:.1})", .{ if (raw_delta >= 0) "+" else "", raw_delta, if (safe_delta >= 0) "+" else "", safe_delta }) catch ""
        else
            std.fmt.bufPrint(&ab, "TARGET {s}{d:.1} dB", .{ if (raw_delta >= 0) "+" else "", raw_delta }) catch "";
        const ax = rx + rw - e.measure(.micro, assist_txt);
        const acol = if (@abs(raw_delta) < 0.4) c.neon else if (finite(tp_max) and raw_delta > safe_delta + 0.3) t.state_warn else t.accent;
        if (ax > rx + 92) e.text(.micro, assist_txt, ax, r.y + 9, acol, clip);
    }
    _ = bigNumber(t, e, rx, r.y + 14, big, fmtDb(&b, i_val, 1), if (finite(i_val) and i_val > target + 1) t.look.die.hot else W.curve, clip);
    const row_y = r.y + 14 + big + 10;
    const small = std.math.clamp(big * 0.45, 10, 20);
    const cells = [_]struct { []const u8, f32, u8 }{
        .{ "MOMENTARY", if (a) |x| x.momentary else -std.math.inf(f32), 1 },
        .{ "SHORT-TERM", if (a) |x| x.short_term else -std.math.inf(f32), 1 },
        .{ "LRA  LU", if (a) |x| x.range else 0, 1 },
        .{ "TRUE PEAK", if (a) |x| @max(x.true_peak[0], x.true_peak[1]) else -std.math.inf(f32), 1 },
    };
    const cw = rw / 2;
    for (cells, 0..) |cc, i| {
        const x = rx + @as(f32, @floatFromInt(i % 2)) * cw;
        const y = row_y + @as(f32, @floatFromInt(i / 2)) * (small + 18);
        e.text(.micro, cc[0], x, y, W.label, clip);
        var bb: [16]u8 = undefined;
        const over = i == 3 and finite(cc[1]) and cc[1] > -1;
        _ = bigNumber(t, e, x, y + 4, small, fmtDb(&bb, cc[1], cc[2]), if (over) t.state_record else c.neon, clip);
    }
    // short-term history with the target line
    const hy = row_y + 2 * (small + 18) + 4;
    const hr: Rect = .{ .x = rx, .y = hy, .w = rw, .h = r.y + r.h - hy };
    if (hr.h > 16) if (a) |x| if (x.short_hist.len > 1) {
        const ty = hr.y + (top_lu - 0) / (top_lu - bot_lu) * hr.h;
        hline(e, hr.x, ty, hr.w, tk.withAlpha(c.neon, 140), clip);
        var tb: [24]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&tb, "TARGET {d:.0}", .{target}) catch "", hr.x + 2, ty - 2, W.label, clip);
        var ys: [types.analysis_hist]f32 = undefined;
        const n = x.short_hist.len;
        for (0..n) |i| {
            const idx = (x.hist_head + i) % n;
            ys[i] = std.math.clamp((top_lu - (x.short_hist[idx] - target)) / (top_lu - bot_lu), 0, 1);
        }
        skin.curve(e, t, hr, ys[0..n], W.curve, t.look.viz.curve, clip);
    };
}

fn width(c: *const Ctx, e: *Emitter, r: Rect, W: skin.Well, clip: Rect) void {
    const t = c.t;
    const a = c.av;
    const bands_on = c.fx[F.width.bands] >= 0.5;
    const field_h = if (bands_on) r.h * 0.6 else r.h - 20;
    // stereo field: a half-disc; the image is a fan centred on the balance, as wide as the width
    const rad = @max(10, @min(r.w / 2, field_h) - 4);
    const cx = r.x + r.w / 2;
    const cy = r.y + rad + 2;
    prim.arc(e, cx, cy, rad, 1.5 * std.math.pi, 2.5 * std.math.pi, W.grid, .{ .thickness = 1 }, clip);
    prim.arc(e, cx, cy, rad * 0.5, 1.5 * std.math.pi, 2.5 * std.math.pi, W.grid, .{ .thickness = 1 }, clip);
    hline(e, cx - rad, cy, rad * 2, W.grid, clip);
    vline(e, cx, cy - rad, rad, W.grid, clip);
    e.text(.micro, "L", cx - rad - 2, cy + 10, W.label, clip);
    e.text(.micro, "R", cx + rad - 4, cy + 10, W.label, clip);
    if (a) |x| if (x.live) {
        const centre = std.math.clamp(x.balance, -1, 1) * std.math.pi / 2.0; // 0 = 12 o'clock
        const spread = std.math.clamp(x.width, 0, 1.5) * std.math.pi / 3.0 + 0.04;
        const a0 = centre - spread;
        const a1 = centre + spread;
        prim.arc(e, cx, cy, rad * 0.95, 2 * std.math.pi + a0, 2 * std.math.pi + a1, tk.withAlpha(c.neon, 90), .{ .thickness = rad * 0.9 }, clip);
        prim.arc(e, cx, cy, rad * 0.98, 2 * std.math.pi + a0, 2 * std.math.pi + a1, c.neon, .{ .thickness = 3, .glow = t.look.glowOf(4) }, clip);
        dot(e, cx + @sin(centre) * rad * 0.98, cy - @cos(centre) * rad * 0.98, 7, W.curve, t.look.glowOf(4), clip);
    };
    var b: [24]u8 = undefined;
    const wv = if (a) |x| x.width else 0;
    _ = bigNumber(t, e, r.x, r.y, @min(22, r.h * 0.12), std.fmt.bufPrint(&b, "{d:.0}%", .{wv * 100}) catch "", c.neon, clip);
    var b2: [24]u8 = undefined;
    const bal = if (a) |x| x.balance else 0;
    e.text(.micro, std.fmt.bufPrint(&b2, "BAL {d:.2}", .{bal}) catch "", r.x + r.w - 52, r.y + 9, W.label, clip);
    if (!bands_on) return;
    const names = [_][]const u8{ "LOW <250", "MID", "HIGH >4k" };
    const by = cy + 18;
    const bh = @max(6, (r.y + r.h - by) / 3 - 10);
    for (names, 0..) |nm, i| {
        const y = by + @as(f32, @floatFromInt(i)) * (bh + 10);
        e.text(.micro, nm, r.x, y + bh / 2 + 3, W.label, clip);
        const bar: Rect = .{ .x = r.x + 56, .y = y, .w = r.w - 56 - 40, .h = bh };
        e.rect(bar, tk.withAlpha(W.grid, 150), 0, clip);
        const u = std.math.clamp((if (a) |x| x.band_width[i] else 0) / 1.5, 0, 1);
        skin.bar(e, t, .{ .x = bar.x, .y = bar.y, .w = bar.w, .h = bar.h }, u, if (u > 0.8) t.state_warn else c.neon, clip);
        var bb: [12]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&bb, "{d:.0}%", .{u * 150}) catch "", bar.x + bar.w + 4, y + bh / 2 + 3, W.label, clip);
    }
}
