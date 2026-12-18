//! R25 Audio panel (Settings ▸ Audio ▸ Audio panel): what is open and whether input arrives —
//! driver, input / output device, rate, buffer, the reported input / output / overall latency
//! (the shift applied to recorded takes), microphone access, one input meter per channel and
//! the one-line fix when input is blocked. Choices live in the Settings ▸ Audio menu; the panel
//! has the test tone and a button that opens that menu. Same D55 kit as the Collaborate dialog.
const std = @import("std");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");
const dsp_db = struct {
    fn of(x: f32) f32 {
        return if (x <= 1e-8) -160 else 20 * std.math.log10(x);
    }
};

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

/// Meter ballistics: instant attack, ~1.5 s fall to silence (display only).
var shown: [T.max_audio_inputs]f32 = @splat(0);
var held: [T.max_audio_inputs]f32 = @splat(0);

const MeterCtx = struct { v: *const View, ch: u8 };

fn drawMeter(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const MeterCtx = @ptrCast(@alignCast(ctx));
    const t = &c.v.tok;
    e.rect(r, t.surface_inset, 2, clip);
    const db = dsp_db.of(shown[c.ch]);
    const frac = std.math.clamp((db + 60) / 60, 0, 1);
    if (frac > 0) {
        const col = if (db > -1) t.state_record else if (db > -12) t.state_warn else t.state_play;
        e.rect(.{ .x = r.x, .y = r.y, .w = r.w * frac, .h = r.h }, col, 2, clip);
    }
    const hf = std.math.clamp((dsp_db.of(held[c.ch]) + 60) / 60, 0, 1);
    if (hf > 0) e.rect(.{ .x = r.x + r.w * hf - 1, .y = r.y, .w = 2, .h = r.h }, t.text_primary, 0, clip);
}

const Fill = struct { color: tk.Rgba };
fn drawFill(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, 6, clip);
}

fn latency(ms: f32, buf: *[32]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:.1} ms", .{ms}) catch "";
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .audio) return;
    const a = &v.status.audio;
    for (0..T.max_audio_inputs) |k| {
        const p = if (k < a.n_inputs) a.in_peaks[k] else 0;
        shown[k] = @max(p, shown[k] * 0.92);
        held[k] = @max(p, held[k] * 0.985);
    }
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const n_meters: usize = @min(a.n_inputs, 8);
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .overlay_backdrop, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = "dialog.audio",
            .tag = .dialog,
            .role = "dialog",
            .name = "Audio",
            .states = k.fmt(",\"running\":{},\"problem\":{}", .{ a.running, a.problem.len > 0 }),
            .dir = .column,
            .pad = .{ .l = 20, .r = 20, .t = 14, .b = 14 },
            .gap = 4,
            .w = .fixed,
            .wv = 440,
            .h = .fixed,
            .hv = 310 + @as(f32, @floatFromInt(n_meters)) * 18 + @as(f32, if (a.problem.len > 0) 40 else 0),
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 80 }, .z = 20, .capture = true },
            .custom = fglass.drawKit, // D187: Clear glass, else solid
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_raised, 6)),
        });
        defer k.end();
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.audio.close", .tag = .dialog_close, .role = "button", .name = "Close", .actions = "[\"click\"]", .w = .fixed, .wv = 20, .h = .fixed, .hv = 20, .floating = .{ .parent_anchor = .{ 1, 0 }, .self_anchor = .{ 1, 0 }, .offset = .{ -10, 10 }, .z = 21 } }, "x", false, t.accent);
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .cross = .center });
        k.text("Audio", .{ .face = .sm, .color = t.text_primary });
        k.end();
        const row = struct {
            fn f(kk: *vw.LK, tt: *const tk.Tokens, id: []const u8, label: []const u8, value: []const u8) void {
                kk.box(.{ .id = id, .role = "text", .name = label, .value = kk.fmt("\"{s}\"", .{value}), .w = .grow, .h = .fixed, .hv = 18, .cross = .center, .gap = 8 });
                kk.box(.{ .w = .fixed, .wv = 150, .h = .grow, .cross = .center });
                kk.text(label, .{ .face = .xs_medium, .color = tt.text_secondary });
                kk.end();
                kk.text(value, .{ .face = .xs_medium, .color = tt.text_primary });
                kk.end();
            }
        }.f;
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        row(k, t, "dialog.audio.driver", "Driver type", a.driver);
        row(k, t, "dialog.audio.input", "Input device", if (a.fake_input) "Fake test signal (TDAW_FAKE_INPUT)" else if (!a.input_on) "No input" else if (a.in_name.len > 0) k.fmt("{s} ({d} in)", .{ a.in_name, a.in_channels }) else "none open");
        row(k, t, "dialog.audio.output", "Output device", if (a.out_name.len > 0) k.fmt("{s} ({d} out)", .{ a.out_name, a.out_channels }) else "none open");
        row(k, t, "dialog.audio.rate", "Sample rate", if (a.pending_rate > 0) k.fmt("{d:.1} kHz ({d:.1} kHz after restart)", .{ a.sample_rate / 1000, a.pending_rate / 1000 }) else k.fmt("{d:.1} kHz", .{a.sample_rate / 1000}));
        row(k, t, "dialog.audio.buffer", "Buffer size", k.fmt("{d} samples", .{a.buffer}));
        row(k, t, "dialog.audio.in_latency", "Input latency", k.fmt("{s}", .{latency(a.in_latency_ms, &b1)}));
        row(k, t, "dialog.audio.out_latency", "Output latency", k.fmt("{s}", .{latency(a.out_latency_ms, &b2)}));
        row(k, t, "dialog.audio.overall", "Overall latency", k.fmt("{s} (incl. {d:.1} ms driver error compensation)", .{ latency(a.overall_ms, &b3), a.driver_comp_ms }));
        row(k, t, "dialog.audio.mic", "Microphone access", switch (a.mic) {
            .granted => "allowed",
            .denied => "blocked",
            .not_asked => "not asked yet (macOS asks on the first input)",
            .unknown => "unknown",
        });
        // input meters
        k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .cross = .center });
        k.text(if (n_meters == 0) "Input: nothing open" else "Input level", .{ .face = .xs_medium, .color = t.text_secondary });
        k.end();
        for (0..n_meters) |ch| {
            const on = (a.in_mask >> @intCast(ch)) & 1 != 0;
            const db = dsp_db.of(held[ch]);
            k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .gap = 8, .cross = .center });
            k.box(.{ .w = .fixed, .wv = 40, .h = .grow, .cross = .center });
            k.text(k.fmt("In {d}", .{ch + 1}), .{ .face = .micro, .color = if (on) t.text_secondary else t.text_dim });
            k.end();
            k.leaf(.{ .id = k.fmt("dialog.audio.meter.{d}", .{ch + 1}), .role = "meter", .name = k.fmt("Input {d}", .{ch + 1}), .value = k.fmt("{d:.1}", .{@max(db, -160)}), .w = .grow, .h = .fixed, .hv = 10, .custom = drawMeter, .custom_ctx = k.keep(MeterCtx, .{ .v = v, .ch = @intCast(ch) }) });
            k.box(.{ .w = .fixed, .wv = 56, .h = .grow, .cross = .center });
            k.text(if (db < -150) "-inf" else k.fmt("{d:.1} dB", .{db}), .{ .face = .micro, .color = t.text_secondary });
            k.end();
            k.end();
        }
        if (a.problem.len > 0) {
            k.box(.{ .id = "dialog.audio.problem", .role = "alert", .name = "Input problem", .value = k.fmt("\"{s}\"", .{a.problem}), .w = .grow, .h = .fixed, .hv = 36, .pad = .{ .l = 8, .r = 8, .t = 4, .b = 4 }, .custom = drawFill, .custom_ctx = k.keep(Fill, .{ .color = tk.withAlpha(t.state_warn, 40) }) });
            k.textOpts(a.problem, .{ .face = .micro, .color = t.text_primary, .wrap = true }, .{ .w = .grow });
            k.end();
        }
        k.leaf(.{ .h = .grow });
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 8, .cross = .center });
        k.leaf(.{ .w = .grow });
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.audio.tone", .tag = .audio_tone, .role = "button", .name = "Test tone", .states = k.fmt(",\"checked\":{}", .{a.test_tone}), .actions = "[\"click\"]", .w = .fixed, .wv = 96, .h = .fixed, .hv = 26 }, "Test tone", a.test_tone, t.accent);
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.audio.settings", .tag = .audio_menu, .role = "button", .name = "Change", .actions = "[\"click\"]", .w = .fixed, .wv = 96, .h = .fixed, .hv = 26 }, "Change…", false, t.accent);
        k.end();
    }
    k.finish();
    k.emit(e, v.kitSink());
}

pub fn pointerDown(v: *View, target: vw.Target) void {
    switch (target) {
        .audio_tone => v.req(.{ .settings = .{ .test_tone = !v.status.audio.test_tone } }),
        .audio_menu => {
            v.dialog = .none;
            const cm = @import("ctx_menu.zig");
            const pr = @import("presence_ui.zig");
            pr.openDrop(v, .settings, cm.nil, pr.settingsRect(v.layout()));
            // open the Audio level straight away
            var buf: [cm.max_items]u8 = undefined;
            const kids = cm.children(&v.ctx, cm.nil, &buf);
            for (kids) |i| if (std.mem.eql(u8, v.ctx.items[i].text(), "Audio")) {
                v.ctx.path[0] = i;
                v.ctx.depth = 1;
            };
        },
        else => {},
    }
}
