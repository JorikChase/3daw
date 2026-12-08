//! M5 pitch: the live readout row of the pitch-correction ("Tune") device. The device's
//! parameters (key, scale, retune speed, humanize, mix, formant) are ordinary FX params drawn by
//! the generic FX panel (`fx_ui.zig`, `core.fx.tune`); this adds, in that panel's header, the
//! detected and the corrected pitch and a ±100-cent meter. The values come through the FX meter
//! path (`Status.fx_gr`: detected Hz, corrected Hz, target note) and are redrawn each frame
//! (D36: nothing is animated).
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Rect = draw.Rect;

const Readout = struct { detected_hz: f32, corrected_hz: f32, note: i32 };

fn decode(g: [3]f32) Readout {
    return .{ .detected_hz = g[0], .corrected_hz = g[1], .note = if (g[0] > 0) @intFromFloat(g[2]) else -1 };
}

/// Header items for a tune device (`g` = its `fx_gr` slots).
pub fn readout(v: *View, dev: *const core.Device, did: []const u8, g: [3]f32) void {
    const t = &v.tok;
    const k = &v.lk;
    const ro = decode(g);
    var nb: [8]u8 = undefined;
    const dc = centsOff(ro.detected_hz, ro.note);
    const cc = centsOff(ro.corrected_hz, ro.note);
    const det_txt = if (ro.detected_hz > 0) k.fmt("{d:.1} Hz {s} {s}{d:.0} c", .{ ro.detected_hz, noteName(ro.note, &nb), sign(dc), @abs(dc) }) else "unvoiced";
    const cor_txt = if (ro.corrected_hz > 0) k.fmt("{d:.1} Hz {s}{d:.1} c", .{ ro.corrected_hz, sign(cc), @abs(cc) }) else "-";
    k.text("In", .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .id = k.fmt("{s}.detected", .{did}), .role = "text", .name = "Detected pitch", .value = k.fmt("{{\"hz\":{d:.2},\"note\":{d}}}", .{ ro.detected_hz, ro.note }), .w = .fixed, .wv = 0 });
    k.text(det_txt, .{ .face = .micro, .color = t.text_primary });
    k.leaf(.{
        .id = k.fmt("{s}.pitch_meter", .{did}),
        .role = "meter",
        .name = "Pitch meter",
        .value = k.fmt("{{\"detected_cents\":{d:.1},\"corrected_cents\":{d:.1}}}", .{ dc, cc }),
        .w = .fixed,
        .wv = 140,
        .h = .fixed,
        .hv = 14,
        .custom = drawMeter,
        .custom_ctx = k.keep(MeterCtx, .{ .t = t, .ro = ro, .bypass = dev.bypass }),
    });
    k.text("Out", .{ .face = .micro, .color = t.text_dim });
    k.leaf(.{ .id = k.fmt("{s}.corrected", .{did}), .role = "text", .name = "Corrected pitch", .value = k.fmt("{{\"hz\":{d:.2}}}", .{ro.corrected_hz}), .w = .fixed, .wv = 0 });
    k.text(cor_txt, .{ .face = .micro, .color = t.accent });
}

const names = [12][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// Note name and cents of a tune device's `fx_gr` slots (Console readout).
pub fn noteAndCents(g: [3]f32, buf: []u8) struct { name: []const u8, cents: f32 } {
    const ro = decode(g);
    if (ro.detected_hz <= 0) return .{ .name = "", .cents = 0 };
    return .{ .name = noteName(ro.note, buf), .cents = centsOff(ro.detected_hz, ro.note) };
}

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

const MeterCtx = struct { t: *const tk.Tokens, ro: Readout, bypass: bool };

/// ±100 cents around the target note: centre tick, detected pitch (dim, top half) and corrected
/// pitch (accent, bottom half).
fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    const t = c.t;
    if (t.look.skinned()) return drawMeterConsole(c, e, r, clip);
    e.rect(r, t.surface_inset, t.radius_sm, clip);
    const mid = r.x + r.w / 2;
    e.rect(.{ .x = mid - 0.5, .y = r.y + 1, .w = 1, .h = r.h - 2 }, t.line_divider, 0, clip);
    if (c.ro.detected_hz <= 0) return;
    const dc = std.math.clamp(centsOff(c.ro.detected_hz, c.ro.note), -100, 100);
    e.rect(.{ .x = mid + dc / 100 * r.w / 2 - 2, .y = r.y + 1, .w = 4, .h = r.h / 2 - 1 }, t.text_dim, 1, clip);
    if (c.ro.corrected_hz > 0 and !c.bypass) {
        const cc = std.math.clamp(centsOff(c.ro.corrected_hz, c.ro.note), -100, 100);
        e.rect(.{ .x = mid + cc / 100 * r.w / 2 - 2, .y = r.y + r.h / 2, .w = 4, .h = r.h / 2 - 1 }, t.accent, 1, clip);
    }
}

/// Console: an LED strip of ±100 cents, the corrected pitch lit in Tune's neon, the detected
/// pitch as a dim cell, the centre cell always marked.
fn drawMeterConsole(c: *const MeterCtx, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const t = c.t;
    const neon = t.look.neon(.tune);
    e.rect(r, t.look.display_well, 0, clip);
    const n: usize = 25;
    const cw = (r.w - 2) / @as(f32, @floatFromInt(n));
    const cell = struct {
        fn at(cents: f32, nn: usize) usize {
            const u = std.math.clamp((cents + 100) / 200, 0, 0.9999);
            return @intFromFloat(u * @as(f32, @floatFromInt(nn)));
        }
    }.at;
    const det: ?usize = if (c.ro.detected_hz > 0) cell(centsOff(c.ro.detected_hz, c.ro.note), n) else null;
    const cor: ?usize = if (c.ro.detected_hz > 0 and c.ro.corrected_hz > 0 and !c.bypass) cell(centsOff(c.ro.corrected_hz, c.ro.note), n) else null;
    for (0..n) |i| {
        const x = r.x + 1 + @as(f32, @floatFromInt(i)) * cw;
        const col = if (cor != null and cor.? == i) neon else if (det != null and det.? == i) t.text_secondary else if (i == n / 2) tk.withAlpha(t.text_primary, 90) else tk.withAlpha(neon, 26);
        e.rect(.{ .x = x, .y = r.y + 2, .w = @max(1, cw - 1), .h = r.h - 4 }, col, 0, clip);
    }
}
