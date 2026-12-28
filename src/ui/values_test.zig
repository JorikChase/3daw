//! D193: reset, copy, paste and type on every value of every panel, driven like a user.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const values = @import("values_ui.zig");

const testing = std.testing;
const View = view.View;
const Target = view.Target;
const Name = core.Name;
const tpq = core.time.ticks_per_quarter;
/// Print how many values each device showed.
const dbg = false;
const cmd: T.Mods = .{ .cmd = true };

/// Two plug-in parameters that only know how to print themselves.
const Plug = struct {
    var vals = [2]f32{ 0.5, 0.25 };
    fn count(_: ?*anyopaque, _: core.Id) u32 {
        return vals.len;
    }
    fn get(_: ?*anyopaque, _: core.Id, i: u32) ?T.PluginParam {
        if (i >= vals.len) return null;
        return .{ .id = i, .name = if (i == 0) "Cutoff" else "Level", .value = vals[i], .display = "" };
    }
    fn describe(_: ?*anyopaque, a: core.project.ParamAddr) ?T.ParamDesc {
        return .{ .name = if (a.param == 0) "Cutoff" else "Level", .default = if (a.param == 0) 1 else 0.75 };
    }
    fn format(_: ?*anyopaque, a: core.project.ParamAddr, u: f32, buf: []u8) []const u8 {
        const hz = 20 * std.math.pow(f32, 1000, u);
        return (if (a.param == 1) std.fmt.bufPrint(buf, "{d:.1} dB", .{u * 72 - 60}) else if (hz >= 1000) std.fmt.bufPrint(buf, "{d:.2} kHz", .{hz / 1000}) else std.fmt.bufPrint(buf, "{d:.1} Hz", .{hz})) catch "";
    }
};

const F = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    h: core.History = .{},
    v: View,
    status: T.Status = .{},
    clip_buf: [96]u8 = undefined,
    clip_len: usize = 0,
    edits: usize = 0,

    fn init(gpa: std.mem.Allocator) !F {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..2) |i| {
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(if (i == 0) "A" else "B") } })).created;
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 8 * tpq } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1720, 1080, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }
    fn deinit(f: *F) void {
        f.v.deinit();
        f.h.deinit(f.gpa);
        f.p.deinit(f.gpa);
    }
    fn frame(f: *F) !void {
        const out = try f.gpa.dupe(T.Request, f.v.update(&f.p, f.status, .{}));
        defer f.gpa.free(out);
        for (out) |r| switch (r) {
            .edit => |e| {
                f.edits += 1;
                _ = try f.h.do(f.gpa, &f.p, e.cmd, e.coalesce);
            },
            .copy_text => |x| {
                f.clip_len = x.text.len;
                @memcpy(f.clip_buf[0..x.text.len], x.text);
            },
            .transport => |t| switch (t) {
                .set_loop => |l| {
                    f.status.loop_start = l.start;
                    f.status.loop_end = l.end;
                },
                .locate => |x| f.status.playhead = x,
                else => {},
            },
            .plugin_param => |x| if (x.param < Plug.vals.len) {
                Plug.vals[x.param] = x.value;
            },
            else => {},
        };
    }
    fn at(f: *F, t: Target) [2]f32 {
        const n = f.v.findNode(t).?;
        const r = n.rect.intersect(n.clip);
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
    fn hover(f: *F, c: [2]f32) !void {
        try f.v.inject(.{ .pointer_move = .{ .x = c[0], .y = c[1] } });
    }
    fn press(f: *F, c: [2]f32, clicks: u8) !void {
        try f.v.inject(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = clicks } });
        try f.v.inject(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
        try f.frame();
    }
    fn double(f: *F, c: [2]f32) !void {
        try f.press(c, 1);
        try f.press(c, 2);
        try f.frame();
    }
    fn key(f: *F, k: T.Key, mods: T.Mods) !void {
        try f.v.inject(.{ .key = .{ .key = k, .mods = mods } });
        try f.frame();
    }
    /// ⌘V as the platform sends it: the key, then the pasteboard's text.
    fn paste(f: *F, s: []const u8) !void {
        try f.v.inject(.{ .key = .{ .key = .v, .mods = cmd } });
        try f.v.inject(.{ .text = .{ .text = s } });
        try f.frame();
        try f.frame(); // the transport's answer
    }
    fn copied(f: *const F) []const u8 {
        return f.clip_buf[0..f.clip_len];
    }
    fn toast(f: *const F) []const u8 {
        return f.v.val.flash.text[0..f.v.val.flash.len];
    }
    fn val(f: *F, t: Target) values.Val {
        return values.read(&f.v, &f.p, t).?;
    }
};

fn near(val: values.Val, a: f64, b: f64) bool {
    const tol = if (val.unit == .bbs or val.unit == .bars) 1 else @max(if (val.log) @abs(b) * 1e-3 else (@min(val.max, 1e6) - val.min) * 1e-4, val.step * 0.51);
    return @abs(a - b) <= tol;
}

/// Every value on screen: copied, changed by a paste, reset by a double-click in one undo step,
/// and brought back by pasting the copied text.
fn sweep(f: *F, seen: *std.StringHashMapUnmanaged(void)) !usize {
    try f.frame();
    try f.frame();
    var ts: std.ArrayList(Target) = .empty;
    defer ts.deinit(f.gpa);
    for (f.v.nodes.items) |n| {
        const val = values.read(&f.v, &f.p, n.target) orelse continue;
        const r = n.rect.intersect(n.clip);
        if (val.unit == .choice or val.def == null or r.w < 2 or r.h < 2) continue;
        if (n.target == .clip_gain or n.target == .piano_vel) continue; // content: only the double-click
        if (!std.meta.eql(f.v.hitTest(r.x + r.w / 2, r.y + r.h / 2), n.target)) continue; // covered
        try ts.append(f.gpa, n.target);
    }
    var done: usize = 0;
    const sel = .{ f.v.sel_track, f.v.sel_clip, f.v.sel_device };
    for (ts.items) |t| {
        // pressing a control selects its track: put the panel back
        f.v.sel_track, f.v.sel_clip, f.v.sel_device = sel;
        try f.frame();
        if (f.v.findNode(t) == null) continue;
        const c = f.at(t);
        if (!std.meta.eql(f.v.hitTest(c[0], c[1]), t)) continue;
        errdefer std.debug.print("value: {any}\n", .{t});
        const v0 = f.val(t);
        const def = v0.def.?;
        // paste a number away from the initial value
        const hi = @min(v0.max, 1e6);
        const want = if (v0.unit == .bbs or v0.unit == .bars) def + 9 * tpq else if (@abs(hi - def) > @abs(def - v0.min)) def + (hi - def) * 0.4 else def - (def - v0.min) * 0.4;
        var b: [96]u8 = undefined;
        const s = values.format(&f.v, v0, want, &b);
        try f.hover(c);
        try f.paste(s);
        const v1 = f.val(t);
        if (near(v1, v1.x, def)) {
            std.debug.print("paste {s} left {d} (def {d})\n", .{ s, v1.x, def });
            return error.PasteDidNothing;
        }
        // copy it (number and unit); an EQ band's panel follows its node
        try f.hover(f.at(t));
        try f.key(.c, cmd);
        try testing.expect(f.copied().len > 0);
        try testing.expect(std.mem.startsWith(u8, f.toast(), "Copied "));
        var keep: [96]u8 = undefined;
        const kept = keep[0..f.clip_len];
        @memcpy(kept, f.copied());
        // double-click: the initial value, one undo step
        const project_edit = t != .position and t != .live and t != .plugin_param; // the app records those
        const c2 = f.at(t);
        try f.double(c2);
        const v2 = f.val(t);
        if (!near(v2, v2.x, v2.def.?)) {
            std.debug.print("reset gave {d}, want {d}\n", .{ v2.x, v2.def.? });
            return error.NotReset;
        }
        if (project_edit) {
            try testing.expect(try f.h.undo(f.gpa, &f.p));
            try f.frame();
            const v3 = f.val(t);
            if (!near(v3, v3.x, v1.x)) {
                std.debug.print("undo gave {d}, want {d}\n", .{ v3.x, v1.x });
                return error.NotOneUndoStep;
            }
            _ = try f.h.redo(f.gpa, &f.p);
            try f.frame();
        }
        // paste the copied text: exactly the value it was copied from
        try f.hover(f.at(t));
        try f.paste(kept);
        const v4 = f.val(t);
        const slack: f64 = if (v1.unit == .host) 1e-2 else 1e-6; // a plug-in's text is all there is
        if (@abs(v4.x - v1.x) > @max(slack, @abs(v1.x) * 1e-6)) {
            std.debug.print("paste back '{s}' gave {d}, want {d}\n", .{ kept, v4.x, v1.x });
            return error.PasteNotExact;
        }
        try f.double(f.at(t));
        try seen.put(f.gpa, @tagName(t), {});
        done += 1;
    }
    return done;
}

test "D193: every value in the header, transport, mixer, clip bar, Clip View and every device resets, copies and pastes" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    f.status.loop_start = 0;
    f.status.loop_end = 16 * tpq;
    f.v.track_scale = 1.5;
    const tr = f.p.tracks.items[0].id;
    const cid = f.p.tracks.items[0].clips.items[0].id;
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = f.p.tracks.items[1].id, .role = .ret } });
    f.v.sel_track = tr;
    f.v.sel_clip = cid;
    var n: usize = 0;
    n += try sweep(&f, &seen); // header, transport, clip bar
    // every device kind on its own
    inline for (@typeInfo(core.project.DeviceKind).@"enum".fields) |fd| {
        const kind: core.project.DeviceKind = @enumFromInt(fd.value);
        if (kind == .plugin) continue;
        errdefer std.debug.print("device: {s}\n", .{fd.name});
        const d = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = kind } })).created;
        f.v.bottom = .devices;
        f.v.bottom_collapsed = false;
        f.v.sel_device = d;
        f.v.sel_track = tr;
        f.v.sel_clip = null;
        if (kind == .eq) { // an EQ shows the selected band's controls
            _ = try f.p.apply(gpa, .{ .set_eq_band = .{ .device = d, .band = 0, .value = .{ .on = true, .freq_hz = 400, .gain_db = 3 } } });
            try f.frame();
            try f.frame();
            try f.press(f.at(.{ .eq_band = .{ .dev = d, .band = 0 } }), 1);
            f.v.sel_track = tr;
        }
        const k = try sweep(&f, &seen);
        if (dbg) std.debug.print("{s}: {d} values\n", .{ fd.name, k });
        n += k;
        _ = try f.p.apply(gpa, .{ .remove_device = .{ .device = d } });
    }
    for ([_][]const u8{ "gain", "pan", "width", "tempo", "fx_param", "shape_depth", "shape_phase", "eq_ctl" }) |want| {
        errdefer std.debug.print("not swept: {s}\n", .{want});
        try testing.expect(seen.contains(want));
    }
    try testing.expect(n > 60);
}

test "D193: every value in the audio and MIDI Clip View, the mixer, a plug-in and the Specimen panel resets, copies and pastes" {
    const gpa = testing.allocator;
    const av = @import("areas_view.zig");
    var f = try F.init(gpa);
    defer f.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    const tr = f.p.tracks.items[0].id;
    const cid = f.p.tracks.items[0].clips.items[0].id;
    // audio Clip View, warped (Beats) and looping
    _ = try f.p.apply(gpa, .{ .set_clip_warp = .{ .clip = cid, .on = true, .mode = .beats } });
    _ = try f.p.apply(gpa, .{ .set_clip_loop = .{ .clip = cid, .on = true, .start = 0, .end = 96_000 } });
    view.clip_view.open(&f.v, &f.p, cid);
    var n = try sweep(&f, &seen);
    if (dbg) std.debug.print("audio clip view: {d}\n", .{n});
    errdefer {
        var it = seen.keyIterator();
        while (it.next()) |k| std.debug.print("{s} ", .{k.*});
    }
    try testing.expect(seen.contains("cv"));
    // MIDI Clip View, the Notes box expanded
    const mt = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("M"), .kind = .midi } })).created;
    const mc = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = mt, .start = 0, .length = 8 * tpq } })).created;
    const nt = (try f.p.apply(gpa, .{ .add_note = .{ .clip = mc, .tick = 0, .length = tpq, .key = 60 } })).created;
    view.piano.open(&f.v, &f.p, mc);
    f.v.cvm.expanded = true;
    try f.frame();
    try f.v.pr.sel.put(gpa, nt, {});
    n = try sweep(&f, &seen);
    if (dbg) std.debug.print("midi clip view: {d}\n", .{n});
    try testing.expect(seen.contains("cvm"));
    // a plug-in's generic rows
    f.v.plugin_params = .{ .count = Plug.count, .get = Plug.get };
    f.v.param_info = .{ .describe = Plug.describe, .format = Plug.format };
    const pd = (try f.p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = Name.from("com.example.filter"), .name = Name.from("Filter") } })).created;
    f.v.bottom = .devices;
    f.v.sel_track = tr;
    f.v.sel_clip = null;
    f.v.sel_device = pd;
    n = try sweep(&f, &seen);
    if (dbg) std.debug.print("plug-in: {d}\n", .{n});
    try testing.expect(seen.contains("plugin_param"));
    // the mixer
    const b = try av.apply(&f.v, av.tree(&f.v).find("main").?, .{ .split = .{ .dir = .vertical, .frac = 0.5, .editor = .mixer } });
    n = try sweep(&f, &seen);
    if (dbg) std.debug.print("mixer: {d}\n", .{n});
    try testing.expect(seen.contains("mix_fader"));
    // the Specimen panel's macros
    _ = try f.p.apply(gpa, .{ .set_instrument = .{ .track = mt, .kind = .specimen } });
    _ = try av.apply(&f.v, b, .{ .set_editor = .specimen_lab });
    f.v.sel_track = mt;
    n = try sweep(&f, &seen);
    if (dbg) std.debug.print("specimen: {d}\n", .{n});
    try testing.expect(seen.contains("lab"));
}

test "D193: ⌘C / ⌘V away from a value still copy and paste clips; over a value they act on it" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    try f.frame();
    const t = f.p.tracks.items[0].id;
    const cid = f.p.tracks.items[0].clips.items[0].id;
    // select the clip by its title, ⌘C there: no value is copied
    const cn = f.v.findNode(.{ .clip = cid }).?.rect;
    try f.press(.{ cn.x + 30, cn.y + 5 }, 1);
    try f.key(.c, cmd);
    try testing.expectEqual(@as(usize, 0), f.clip_len);
    // over the volume: the value
    try f.hover(f.at(.{ .gain = t }));
    try f.paste("\u{2212}7,5 dB");
    try testing.expectApproxEqAbs(@as(f32, -7.5), f.p.tracks.items[0].gain_db, 1e-4);
    try testing.expectEqualStrings("Volume pasted: -7.5 dB", f.toast());
    try f.key(.c, cmd);
    try testing.expectEqualStrings("-7.5 dB", f.copied());
    // out of range: clamped, and it says so; a wrong unit or words change nothing
    try f.paste("90 dB");
    try testing.expectEqual(view.gain_max, f.p.tracks.items[0].gain_db);
    try testing.expect(std.mem.endsWith(u8, f.toast(), "(limit)"));
    const steps = f.edits;
    try f.paste("440 Hz");
    try f.paste("hello");
    try testing.expectEqual(steps, f.edits);
    try testing.expect(std.mem.endsWith(u8, f.toast(), "is not a value"));
    // the confirmation goes away by itself
    for (0..values.flash_frames + 1) |_| try f.frame();
    try testing.expectEqual(@as(u16, 0), f.v.val.flash.frames);
}

test "D193: units convert; Return or a digit over a value types; Esc cancels; two quick clicks on a choice step it twice" {
    const gpa = testing.allocator;
    var f = try F.init(gpa);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const d = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .compressor } })).created;
    f.v.sel_track = tr;
    f.v.bottom = .devices;
    try f.frame();
    try f.frame();
    const specs = core.fx.specs(.compressor);
    var ms: ?u32 = null;
    for (specs, 0..) |s, i| if (ms == null and std.mem.eql(u8, s.unit, "ms")) {
        ms = @intCast(i);
    };
    const t: Target = .{ .fx_param = .{ .dev = d, .param = ms.? } };
    const cv = values.read(&f.v, &f.p, t).?;
    try testing.expectEqual(values.Parsed{ .ok = 20 }, values.parse(&f.v, cv, "0.02 s"));
    try testing.expectEqual(values.Parsed.wrong_unit, values.parse(&f.v, cv, "3 dB"));
    const hz: values.Val = .{ .x = 100, .min = 20, .max = 20_000, .unit = .hz };
    try testing.expectEqual(values.Parsed{ .ok = 1250 }, values.parse(&f.v, hz, "1.25 kHz"));
    try testing.expectEqual(values.Parsed{ .ok = 440 }, values.parse(&f.v, hz, "440"));
    const pn: values.Val = .{ .x = 0, .min = -1, .unit = .pan };
    try testing.expectEqual(values.Parsed{ .ok = -0.5 }, values.parse(&f.v, pn, "25L"));
    try testing.expectEqual(values.Parsed{ .ok = 0 }, values.parse(&f.v, pn, "C"));
    try testing.expectEqual(values.Parsed.not_a_number, values.parse(&f.v, pn, "L"));
    // Return over the bar: type
    try f.hover(f.at(t));
    try f.key(.enter, .{});
    try testing.expect(values.isEditing(&f.v, t));
    try f.v.inject(.{ .text = .{ .text = "12" } });
    try f.key(.enter, .{});
    try testing.expectApproxEqRel(@as(f64, 12), values.read(&f.v, &f.p, t).?.x, 1e-4);
    // a digit starts typing with itself
    try f.v.inject(.{ .key = .{ .key = .digit3 } });
    try f.v.inject(.{ .text = .{ .text = "3" } });
    try f.frame();
    try testing.expectEqualStrings("3", f.v.val.edit.?.buf[0..f.v.val.edit.?.len]);
    try f.key(.escape, .{});
    try testing.expectApproxEqRel(@as(f64, 12), values.read(&f.v, &f.p, t).?.x, 1e-4);
    // Tab focus: ↑ nudges, ⌘C copies the focused value although the pointer is elsewhere
    try f.hover(.{ 2, 2 });
    f.v.focus = t;
    f.v.focus_visible = true;
    try f.key(.up, .{});
    try testing.expect(values.read(&f.v, &f.p, t).?.x > 12.1);
    try f.key(.c, cmd);
    try testing.expect(std.mem.endsWith(u8, f.copied(), " ms"));
}
