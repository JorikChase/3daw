//! D119 crash recovery dialog: shown once at launch when the last session ended without a clean
//! quit and left unsaved work. One sheet under the top bar (like the render dialog), modal:
//! "Recover" brings the project back with its undo history (unsaved until saved), "Discard"
//! deletes the backup. The app fills `View.recovery` and opens it (recovery_ctl.zig).
//! Keys: Return = Recover. Escape does nothing: discarding work needs a click.
const std = @import("std");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub fn answer(v: *View, a: T.RecoveryAnswer) void {
    if (v.dialog != .recovery) return;
    v.dialog = .none;
    v.req(.{ .recovery = a });
}

pub fn pointerDown(v: *View, target: vw.Target) void {
    switch (target) {
        .recovery_ctl => |a| answer(v, a),
        else => {},
    }
}

pub fn key(v: *View, k: T.Key) void {
    switch (k) {
        .enter => answer(v, .recover),
        else => {},
    }
}

const Fill = struct { color: tk.Rgba, radius: f32 = 8 };
fn drawFill(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, c.radius, clip);
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .recovery) return;
    const o = &v.recovery;
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    _ = k.begin(full, full);
    {
        // modal: the backdrop takes clicks without closing anything
        k.box(.{ .tag = .dialog, .w = .grow, .h = .grow, .custom = drawFill, .custom_ctx = k.keep(Fill, .{ .color = tk.withAlpha(t.surface_inset, 120), .radius = 0 }) });
        defer k.end();
        k.box(.{
            .id = "dialog.recovery",
            .tag = .dialog,
            .role = "dialog",
            .name = "Recover unsaved work",
            .states = k.fmt(",\"project\":{f},\"saved\":{f},\"undo_steps\":{d},\"undo_dropped\":{d},\"untitled\":{}", .{ std.json.fmt(o.name(), .{}), std.json.fmt(o.when(), .{}), o.steps, o.dropped, o.untitled }),
            .dir = .column,
            .pad = .{ .l = 20, .r = 20, .t = 16, .b = 14 },
            .gap = 6,
            .w = .fixed,
            .wv = 460,
            .h = .fixed,
            .hv = if (o.dropped > 0) 200 else 176,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 64 }, .z = 30, .capture = true },
            .custom = fglass.drawKit, // D187: Clear glass, else solid
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_raised, 8)),
        });
        defer k.end();
        line(k, "3DAW did not quit normally last time.", .sm, t.text_primary);
        line(k, k.fmt("Unsaved changes to \"{s}\" were backed up at {s}.", .{ o.name(), o.when() }), .sm, t.text_primary);
        line(k, if (o.steps > 0) k.fmt("Recover them? The project opens unsaved, with its {d} undo step{s}.", .{ o.steps, if (o.steps == 1) "" else "s" }) else "Recover them? The project opens unsaved.", .micro, t.text_secondary);
        // D124: backups keep the last 30 undo steps; say what is gone
        var gb: [160]u8 = undefined;
        if (o.dropped > 0) line(k, k.fmt("{s}", .{olderGone(&gb, o.dropped)}), .micro, t.text_secondary);
        line(k, "Discard deletes the backup; the last saved version stays as it is.", .micro, t.text_dim);
        k.leaf(.{ .h = .grow });
        k.box(.{ .w = .grow, .h = .fixed, .hv = 28, .gap = 10, .cross = .center });
        k.leaf(.{ .w = .grow });
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.recovery.discard", .tag = .{ .recovery_ctl = .discard }, .role = "button", .name = "Discard", .actions = "[\"click\"]", .w = .fixed, .wv = 96, .h = .fixed, .hv = 26 }, "Discard", false, t.accent);
        wg.button(k, t, vw.LK.Opts{ .id = "dialog.recovery.recover", .tag = .{ .recovery_ctl = .recover }, .role = "button", .name = "Recover", .actions = "[\"click\"]", .w = .fixed, .wv = 110, .h = .fixed, .hv = 26 }, "Recover", true, t.accent);
        k.end();
    }
    k.finish();
    k.emit(e, v.kitSink());
}

/// D124: the dialog's line about the undo steps a backup did not keep.
pub fn olderGone(buf: []u8, dropped: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Backups keep the last 30 undo steps: the {d} older step{s} {s} gone.", .{ dropped, if (dropped == 1) "" else "s", if (dropped == 1) "is" else "are" }) catch "Backups keep the last 30 undo steps: older steps are gone.";
}

fn line(k: *vw.LK, s: []const u8, face: anytype, color: tk.Rgba) void {
    k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .center });
    k.text(s, .{ .face = face, .color = color });
    k.end();
}

const testing = std.testing;

test "recovery offer keeps whole UTF-8 characters" {
    var o: T.RecoveryOffer = .{};
    o.setName("Song \u{00e9}");
    try testing.expectEqualStrings("Song \u{00e9}", o.name());
    var long: [200]u8 = @splat('a');
    long[95] = 0xc3;
    long[96] = 0xa9;
    o.setName(&long);
    try testing.expectEqual(@as(usize, 95), o.name().len);
}

test "D124: the recovery dialog says how many older undo steps are gone" {
    var b: [160]u8 = undefined;
    try testing.expectEqualStrings("Backups keep the last 30 undo steps: the 170 older steps are gone.", olderGone(&b, 170));
    try testing.expectEqualStrings("Backups keep the last 30 undo steps: the 1 older step is gone.", olderGone(&b, 1));
}
