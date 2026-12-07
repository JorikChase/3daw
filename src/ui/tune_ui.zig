//! M5 pitch: the pitch-correction ("Tune") device panel. Six parameter sliders (key, scale,
//! retune speed, humanize, mix, formant) bound to `ParamAddr{ device, tune_params.* }`, so they
//! record automation like every other control, and a live readout of the detected and corrected
//! pitch from `Status.tunes` (D36: the values are redrawn each frame, nothing is animated).
//! Edits are `set_tune` commands (one undo step per drag).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const devices = @import("devices_ui.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;
const TP = core.project.tune_params;

const slider_w: f32 = 118;

pub fn body(v: *View, L: Layout, tr: *const core.Track, dev: *const core.Device) void {
    _ = L;
    const t = &v.tok;
    const k = &v.lk;
    const s = dev.tune;
    const did = devices.deviceBox(v, tr, dev, .{ .w = .grow, .h = .grow, .dir = .column, .pad = .{ .l = 12, .r = 12, .t = 8 }, .gap = 10 });
    defer k.end();
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .gap = 10, .cross = .center });
        defer k.end();
        const fill = tk.withAlpha(t.accent, 140);
        var buf: [32]u8 = undefined;
        var param: u32 = 0;
        while (param < TP.count) : (param += 1) {
            const u = TP.fromReal(param, s.real(param));
            const txt = TP.format(param, u, &buf);
            k.leaf(.{
                .id = k.fmt("{s}.{s}", .{ did, ids[param] }),
                .tag = .{ .tune_param = .{ .dev = dev.id, .param = param } },
                .role = "slider",
                .name = TP.names[param],
                .value = k.fmt("{{\"current\":{d:.3},\"min\":0,\"max\":1,\"text\":\"{s}\"}}", .{ u, txt }),
                .actions = "[\"drag\"]",
                .w = .fixed,
                .wv = slider_w,
                .h = .fixed,
                .hv = 18,
                .custom = wg.drawSlider,
                .custom_ctx = k.keep(wg.SliderCtx, .{ .t = t, .u = u, .label = k.fmt("{s} {s}", .{ short[param], txt }), .fill = fill }),
            });
        }
    }
    // live readout: detected vs corrected pitch, as text and on a ±100 cent strip around the note
    const ro = readout(v, dev.id);
    var nb: [8]u8 = undefined;
    const det_txt = if (ro.detected_hz > 0) k.fmt("{d:.1} Hz  ({s} {s}{d:.0} c)", .{ ro.detected_hz, noteName(ro.note, &nb), sign(centsOff(ro.detected_hz, ro.note)), @abs(centsOff(ro.detected_hz, ro.note)) }) else "no pitch (unvoiced: passes through)";
    const cor_txt = if (ro.corrected_hz > 0) k.fmt("{d:.1} Hz  ({s}{d:.1} c)", .{ ro.corrected_hz, sign(centsOff(ro.corrected_hz, ro.note)), @abs(centsOff(ro.corrected_hz, ro.note)) }) else "-";
    {
        k.box(.{ .w = .grow, .h = .fixed, .hv = 16, .gap = 16, .cross = .center });
        defer k.end();
        k.text("Detected", .{ .face = .micro, .color = t.text_dim });
        k.leaf(.{ .id = k.fmt("{s}.detected", .{did}), .role = "text", .name = "Detected pitch", .value = k.fmt("{{\"hz\":{d:.2},\"note\":{d}}}", .{ ro.detected_hz, ro.note }), .w = .fixed, .wv = 0 });
        k.text(det_txt, .{ .face = .sm, .color = t.text_primary });
        k.text("Corrected", .{ .face = .micro, .color = t.text_dim });
        k.leaf(.{ .id = k.fmt("{s}.corrected", .{did}), .role = "text", .name = "Corrected pitch", .value = k.fmt("{{\"hz\":{d:.2}}}", .{ro.corrected_hz}), .w = .fixed, .wv = 0 });
        k.text(cor_txt, .{ .face = .sm, .color = t.accent });
        k.text(k.fmt("latency {d:.1} ms (compensated)", .{latencyMs()}), .{ .face = .micro, .color = t.text_dim });
    }
    k.leaf(.{
        .id = k.fmt("{s}.meter", .{did}),
        .role = "meter",
        .name = "Pitch meter",
        .w = .grow,
        .h = .fixed,
        .hv = 26,
        .custom = drawMeter,
        .custom_ctx = k.keep(MeterCtx, .{ .t = t, .ro = ro, .bypass = dev.bypass }),
    });
}

const ids = [TP.count][]const u8{ "key", "scale", "speed", "humanize", "mix", "formant" };
const short = [TP.count][]const u8{ "Key", "Scale", "Speed", "Human", "Mix", "Formant" };

fn latencyMs() f32 {
    // dsp.tune: ceil(2.3·fs/70) + 2 samples; the same at every rate in ms (≈ 32.9)
    return 2.3 / 70.0 * 1000;
}

fn readout(v: *const View, dev: core.Id) T.TuneReadout {
    for (v.status.tunes) |r| if (r.device == dev) return r;
    return .{ .device = dev };
}

const names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

fn noteName(note: i32, buf: []u8) []const u8 {
    if (note < 0) return "-";
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[@intCast(@mod(note, 12))], @divFloor(note, 12) - 1 }) catch "?";
}

fn sign(x: f32) []const u8 {
    return if (x < 0) "-" else "+";
}

fn centsOff(hz: f32, note: i32) f32 {
    if (note < 0 or hz <= 0) return 0;
    const m = 69 + 12 * @log2(@as(f64, hz) / 440);
    return @floatCast(100 * (m - @as(f64, @floatFromInt(note))));
}

const MeterCtx = struct { t: *const tk.Tokens, ro: T.TuneReadout, bypass: bool };

/// ±100 cents around the target note: a tick at 0, the detected pitch (dim) and the corrected
/// pitch (accent) as markers.
fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    const mid = r.x + r.w / 2;
    e.rect(.{ .x = mid - 0.5, .y = r.y + 2, .w = 1, .h = r.h - 4 }, t.line_divider, 0, clip);
    for ([_]f32{ -50, 50 }) |cs| e.rect(.{ .x = mid + cs / 100 * r.w / 2 - 0.5, .y = r.y + r.h - 6, .w = 1, .h = 4 }, t.line_divider, 0, clip);
    if (c.ro.detected_hz <= 0) return;
    const dc = std.math.clamp(centsOff(c.ro.detected_hz, c.ro.note), -100, 100);
    e.rect(.{ .x = mid + dc / 100 * r.w / 2 - 2, .y = r.y + 3, .w = 4, .h = r.h / 2 - 3 }, t.text_dim, 1, clip);
    if (c.ro.corrected_hz > 0 and !c.bypass) {
        const cc = std.math.clamp(centsOff(c.ro.corrected_hz, c.ro.note), -100, 100);
        e.rect(.{ .x = mid + cc / 100 * r.w / 2 - 2, .y = r.y + r.h / 2, .w = 4, .h = r.h / 2 - 3 }, t.accent, 1, clip);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, p: *const core.Project, target: vw.Target, x: f32) void {
    switch (target) {
        .tune_param => |tp| if (p.findDevice(tp.dev)) |loc| {
            const s = p.tracks.items[loc.track].devices.items[loc.device].tune;
            const n = v.findNode(target) orelse return;
            const start = TP.fromReal(tp.param, s.real(tp.param));
            v.drag = .{ .tune_param = .{ .dev = tp.dev, .param = tp.param, .x0 = x, .v0 = start, .w = n.rect.w, .t0 = s } };
            v.gestureBegin(.{ .owner = tp.dev, .param = tp.param }, start);
        },
        .add_tune => |track| v.edit(.{ .add_device = .{ .track = track, .kind = .tune } }, 0),
        else => {},
    }
}

pub fn pointerDrag(v: *View, x: f32, mods: T.Mods) void {
    switch (v.drag) {
        .tune_param => |d| {
            const k: f32 = if (mods.shift) 0.1 else 1;
            const u = std.math.clamp(d.v0 + (x - d.x0) / d.w * k, 0, 1);
            var s = d.t0;
            s.setReal(d.param, TP.toReal(d.param, u));
            v.edit(.{ .set_tune = .{ .device = d.dev, .value = s } }, v.dragKey(11, d.dev));
            v.gestureChange(u);
        },
        else => {},
    }
}
