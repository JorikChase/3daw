//! "Audio keeps dropping out": a small card under the top bar with the next larger buffer, one
//! click away. Not modal: everything else goes on working, and playing. The app decides when
//! (`Status.audio.offer_buffer`, app/dropouts.zig) and takes it away again.
const std = @import("std");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");

pub const Ctl = enum { use, no };

pub fn pointerDown(v: *vw.View, c: Ctl) void {
    const n = v.status.audio.offer_buffer;
    if (n == 0) return;
    v.req(.{ .settings = switch (c) {
        .use => .{ .buffer = n },
        .no => .buffer_offer_no,
    } });
}

const Fill = struct { edge: tk.Rgba, fill: tk.Rgba };
fn drawCard(ctx: ?*const anyopaque, e: *draw.Emitter, r: draw.Rect, clip: draw.Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, tk.withAlpha(c.edge, 255), 8, clip);
    e.rect(.{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 }, tk.withAlpha(c.fill, 255), 7, clip);
}

pub fn emit(v: *vw.View, e: *draw.Emitter, L: vw.Layout) void {
    const a = &v.status.audio;
    if (a.offer_buffer == 0 or v.dialog != .none or L.w < 380) return;
    const t = &v.tok;
    const k = &v.lk;
    const full = draw.Rect{ .w = L.w, .h = L.h };
    _ = k.begin(full, full);
    {
        k.box(.{
            .id = "dropouts",
            .role = "status",
            .name = "Audio keeps dropping out",
            .states = k.fmt(",\"count\":{d},\"offer\":{d}", .{ a.offer_count, a.offer_buffer }),
            .dir = .column,
            .pad = .{ .l = 14, .r = 14, .t = 10, .b = 10 },
            .gap = 4,
            .w = .fixed,
            .wv = 352,
            .h = .fixed,
            .hv = 92,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 1, 0 }, .self_anchor = .{ 1, 0 }, .offset = .{ -12, 64 }, .z = 28, .capture = true },
            .custom = drawCard, // solid, not glass: it lies over live controls
            .custom_ctx = k.keep(Fill, .{ .edge = t.line_divider, .fill = t.surface_raised }),
        });
        defer k.end();
        line(k, k.fmt("The audio dropped out {d} times.", .{a.offer_count}), .sm, t.text_primary);
        const ms = if (a.sample_rate > 0) @as(f64, @floatFromInt(a.offer_buffer - a.buffer)) / a.sample_rate * 1000 else 0;
        line(k, k.fmt("A larger buffer helps; keys then sound {d:.1} ms later.", .{ms}), .micro, t.text_secondary);
        k.box(.{ .w = .grow, .h = .fixed, .hv = 28, .gap = 8, .cross = .center });
        k.leaf(.{ .w = .grow });
        wg.button(k, t, vw.LK.Opts{ .id = "dropouts.no", .tag = .{ .dropout = .no }, .role = "button", .name = "Not now", .actions = "[\"click\"]", .w = .fixed, .wv = 80, .h = .fixed, .hv = 24 }, "Not now", false, t.accent);
        wg.button(k, t, vw.LK.Opts{ .id = "dropouts.use", .tag = .{ .dropout = .use }, .role = "button", .name = "Use the larger buffer", .actions = "[\"click\"]", .w = .fixed, .wv = 130, .h = .fixed, .hv = 24 }, k.fmt("Use {d} samples", .{a.offer_buffer}), true, t.accent);
        k.end();
    }
    k.finish();
    k.emit(e, v.kitSink());
}

fn line(k: *vw.LK, s: []const u8, face: anytype, color: anytype) void {
    k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .center });
    k.text(s, .{ .face = face, .color = color });
    k.end();
}
