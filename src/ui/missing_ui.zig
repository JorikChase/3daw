//! D120 missing media dialog: one sheet under the top bar listing the project's audio files that
//! were not found (their clips play silence and draw as offline) and how many plug-ins are not
//! installed. Rows: name, where it was found or the candidate in view, and per row Locate… and
//! Replace…; a row with several candidates steps through them (‹ ›) and Uses one. Bottom:
//! Search Folder…, Automatic Search, Close. The app fills `View.missing` every frame while the
//! dialog is open (missing_ctl.zig) and does the work for each request.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const fglass = @import("float_glass.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");
const wg = @import("layout/widgets.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub const Op = enum(u8) { search_folder, auto_search, close, locate, replace, prev, next, use };

pub fn pointerDown(v: *View, target: vw.Target) void {
    const c = switch (target) {
        .missing_ctl => |x| x,
        else => return,
    };
    const op: Op = @enumFromInt(c.op);
    switch (op) {
        .search_folder => v.req(.{ .missing_media = .search_folder }),
        .auto_search => v.req(.{ .missing_media = .auto_search }),
        .close => {
            v.dialog = .none;
            v.req(.{ .missing_media = .close });
        },
        .locate => v.req(.{ .missing_media = .{ .locate = c.media } }),
        .replace => v.req(.{ .missing_media = .{ .replace = c.media } }),
        .prev, .next, .use => {
            const r = row(v, c.media) orelse return;
            if (r.n == 0) return;
            switch (op) {
                .prev, .next => {
                    r.sel = if (op == .prev) (if (r.sel == 0) r.n - 1 else r.sel - 1) else (r.sel + 1) % r.n;
                    v.req(.{ .missing_media = .{ .select = .{ .media = c.media, .idx = r.sel } } });
                },
                else => v.req(.{ .missing_media = .{ .pick = .{ .media = c.media, .idx = r.sel } } }),
            }
        },
    }
}

fn row(v: *View, media: core.MediaId) ?*T.MissingRow {
    for (v.missing.rows[0..v.missing.n]) |*r| if (r.media == media) return r;
    return null;
}

pub fn key(v: *View, k: T.Key) void {
    switch (k) {
        .escape => {
            v.dialog = .none;
            v.req(.{ .missing_media = .close });
        },
        else => {},
    }
}

const Fill = struct { color: tk.Rgba, radius: f32 = 8 };
fn drawFill(ctx: ?*const anyopaque, e: *draw.Emitter, r: Rect, clip: Rect) void {
    const c: *const Fill = @ptrCast(@alignCast(ctx));
    e.rect(r, c.color, c.radius, clip);
}

fn btn(v: *View, id: []const u8, op: Op, media: core.MediaId, label: []const u8, w: f32, primary: bool) void {
    const t = &v.tok;
    wg.button(&v.lk, t, vw.LK.Opts{ .id = id, .tag = .{ .missing_ctl = .{ .op = @intFromEnum(op), .media = media } }, .role = "button", .name = label, .actions = "[\"click\"]", .w = .fixed, .wv = w, .h = .fixed, .hv = 20 }, label, primary, t.accent);
}

const row_h = 40;

/// The line under the title: clips play silence only when audio files are missing.
pub fn note(buf: []u8, files: usize, plugins: usize) []const u8 {
    const clips = "Their clips play silence until found.";
    if (plugins == 0) return clips ++ " Found files are copied into the project.";
    const lead = if (files > 0) clips ++ " " else "";
    if (plugins == 1) return std.fmt.bufPrint(buf, "{s}1 plug-in is not installed: it passes audio through and keeps its settings.", .{lead}) catch clips;
    return std.fmt.bufPrint(buf, "{s}{d} plug-ins are not installed: they pass audio through and keep their settings.", .{ lead, plugins }) catch clips;
}

pub fn emit(v: *View, e: *draw.Emitter, L: Layout) void {
    if (v.dialog != .missing) return;
    var buf: [192]u8 = undefined;
    const mv = &v.missing;
    const t = &v.tok;
    const k = &v.lk;
    const full = Rect{ .w = L.w, .h = L.h };
    const rows_h: f32 = @floatFromInt(@max(mv.n, 1) * (row_h + 4));
    const h = @min(L.h - 80, 118 + rows_h);
    _ = k.begin(full, full);
    {
        k.box(.{ .tag = .dialog, .w = .grow, .h = .grow });
        defer k.end();
        k.box(.{
            .id = "dialog.missing",
            .tag = .dialog,
            .role = "dialog",
            .name = "Missing files",
            .states = k.fmt(",\"missing\":{d},\"found\":{d},\"plugins\":{d},\"searching\":{},\"files_seen\":{d}", .{ mv.total, mv.found, mv.plugins, mv.searching, mv.files_seen }),
            .dir = .column,
            .pad = .{ .l = 18, .r = 18, .t = 14, .b = 12 },
            .gap = 4,
            .w = .fixed,
            .wv = 640,
            .h = .fixed,
            .hv = h,
            .clip = true,
            .floating = .{ .to_root = true, .parent_anchor = .{ 0.5, 0 }, .self_anchor = .{ 0.5, 0 }, .offset = .{ 0, 56 }, .z = 25, .capture = true },
            .custom = fglass.drawKit, // D187: Clear glass, else solid
            .custom_ctx = k.keep(fglass.Kit, fglass.kit(v, t.surface_raised, 8)),
        });
        defer k.end();
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 20, .cross = .center });
            const left = mv.total - mv.found;
            k.text(if (mv.total == 0) "Missing plug-ins" else if (left == 0) k.fmt("All {d} missing audio files found", .{mv.total}) else k.fmt("{d} of {d} audio files missing", .{ left, mv.total }), .{ .face = .sm, .color = t.text_primary });
            k.leaf(.{ .w = .grow });
            if (mv.searching) k.text(k.fmt("searching… {d} files", .{mv.files_seen}), .{ .face = .micro, .color = t.accent }) else if (mv.files_seen > 0) k.text(k.fmt("{d} files searched", .{mv.files_seen}), .{ .face = .micro, .color = t.text_dim });
            k.end();
        }
        {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 16, .cross = .center });
            k.text(k.fmt("{s}", .{note(&buf, mv.total, mv.plugins)}), .{ .face = .micro, .color = t.text_secondary });
            k.end();
        }
        for (mv.rows[0..mv.n]) |*r| {
            const id = k.fmt("dialog.missing.media.{d}", .{r.media});
            k.box(.{ .id = id, .role = "row", .name = r.name(), .states = k.fmt(",\"media\":{d},\"state\":\"{t}\",\"candidates\":{d},\"selected\":{d}", .{ r.media, r.state, r.n, r.sel }), .value = k.fmt("{f}", .{std.json.fmt(r.detail(), .{})}), .w = .grow, .h = .fixed, .hv = row_h, .dir = .column, .pad = .{ .l = 8, .r = 6, .t = 3, .b = 3 }, .bg = t.surface_inset, .radius = t.radius_sm });
            defer k.end();
            {
                k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .center, .gap = 5 });
                defer k.end();
                k.box(.{ .w = .grow, .h = .fixed, .hv = 18, .cross = .center, .clip = true });
                k.text(r.name(), .{ .face = .sm, .color = if (r.state == .found) t.text_secondary else t.text_primary });
                k.end();
                switch (r.state) {
                    .found => k.text("found", .{ .face = .micro, .color = t.accent }),
                    .choose => {
                        k.text(k.fmt("{d} of {d}", .{ r.sel + 1, r.n }), .{ .face = .micro, .color = t.state_warn });
                        btn(v, k.fmt("{s}.prev", .{id}), .prev, r.media, "<", 22, false);
                        btn(v, k.fmt("{s}.next", .{id}), .next, r.media, ">", 22, false);
                        btn(v, k.fmt("{s}.use", .{id}), .use, r.media, "Use", 44, true);
                    },
                    .missing => k.text("missing", .{ .face = .micro, .color = t.state_warn }),
                }
                if (r.state != .found) btn(v, k.fmt("{s}.locate", .{id}), .locate, r.media, "Locate...", 66, false);
                btn(v, k.fmt("{s}.replace", .{id}), .replace, r.media, "Replace...", 70, false);
            }
            {
                k.box(.{ .w = .grow, .h = .fixed, .hv = 14, .cross = .center, .clip = true });
                defer k.end();
                k.text(r.detail(), .{ .face = .micro, .color = t.text_dim });
            }
        }
        if (mv.total > mv.n) {
            k.box(.{ .w = .grow, .h = .fixed, .hv = 14 });
            k.text(k.fmt("…and {d} more (media_missing lists all)", .{mv.total - mv.n}), .{ .face = .micro, .color = t.text_dim });
            k.end();
        }
        k.leaf(.{ .h = .grow });
        k.box(.{ .w = .grow, .h = .fixed, .hv = 26, .gap = 8, .cross = .center });
        btn(v, "dialog.missing.search_folder", .search_folder, 0, "Search Folder...", 120, false);
        btn(v, "dialog.missing.auto_search", .auto_search, 0, "Automatic Search", 124, false);
        k.leaf(.{ .w = .grow });
        btn(v, "dialog.missing.close", .close, 0, "Close", 80, true);
        k.end();
    }
    k.finish();
    k.emit(e, v.kitSink());
}
