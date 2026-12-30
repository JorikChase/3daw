//! Headless tests for src/ui: layout, hit-testing, input → requests (synthetic events through
//! the same queue as OS input), tree. Every emitted edit is applied to a real core.Project, so
//! a command the model would reject fails the test.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const view = @import("view.zig");
const View = view.View;
const testing = std.testing;
const tpq = core.time.ticks_per_quarter;
const Name = core.Name;
const Rect = @import("draw.zig").Rect;
const draw = @import("draw.zig");
const mixer_ui = @import("mixer_ui.zig");
const states_ui = @import("states_ui.zig");

const Fixture = struct {
    gpa: std.mem.Allocator,
    p: core.Project,
    v: View,
    pres: T.Presence = .{},

    fn init(gpa: std.mem.Allocator, n_tracks: usize) !Fixture {
        var p: core.Project = .{};
        errdefer p.deinit(gpa);
        _ = try p.addMedia(gpa, "media/0001.wav", 48_000, 2, 48_000 * 60);
        for (0..n_tracks) |i| {
            var b: [16]u8 = undefined;
            const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from(try std.fmt.bufPrint(&b, "T{d}", .{i})), .color = 0x4c9bff } })).created;
            // clips at bar 1 (1 bar) and bar 3 (2 bars), media offset 0 / 1 s
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 0, .length = 4 * tpq, .name = Name.from("a") } });
            _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 8 * tpq, .length = 8 * tpq, .offset = 48_000, .name = Name.from("b") } });
        }
        var v = try View.init(gpa, tk.defaults());
        v.resize(1440, 900, 2);
        return .{ .gpa = gpa, .p = p, .v = v };
    }

    fn deinit(f: *Fixture) void {
        f.v.deinit();
        f.p.deinit(f.gpa);
    }

    /// One frame; applies all edits to the project (must succeed). Returns a copy of the requests.
    fn frame(f: *Fixture, status: T.Status) ![]T.Request {
        const reqs = f.v.update(&f.p, status, f.pres);
        const out = try f.gpa.dupe(T.Request, reqs);
        for (out) |r| switch (r) {
            .edit => |e| _ = try f.p.apply(f.gpa, e.cmd),
            else => {},
        };
        return out;
    }

    fn ev(f: *Fixture, e: T.Event) !void {
        try f.v.inject(e);
    }

    fn centre(f: *Fixture, target: view.Target) [2]f32 {
        const n = f.v.findNode(target) orelse @panic("node not drawn");
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }

    fn click(f: *Fixture, target: view.Target, mods: T.Mods) !void {
        const c = f.centre(target);
        try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1], .mods = mods } });
        try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1], .mods = mods } });
    }
};

test "layout: fixed M1 workspace regions do not overlap" {
    const t = tk.defaults();
    const L = view.Layout.compute(1440, 900, &t);
    try testing.expect(L.top.y + L.top.h <= L.ruler.y);
    try testing.expect(L.ruler.y + L.ruler.h <= L.arr.y);
    try testing.expect(L.arr.y + L.arr.h <= L.panel.y);
    try testing.expectEqual(@as(f32, 900), L.panel.y + L.panel.h);
    try testing.expectEqual(L.headers.x + L.headers.w, L.lanes.x);
    const R = view.transportRects(L);
    for ([_]@import("draw.zig").Rect{ R.play, R.stop, R.record, R.loop, R.position, R.tempo, R.meter }) |r| {
        try testing.expect(r.y >= 0 and r.y + r.h <= L.top.h);
    }
    const P = view.deviceParts(L);
    try testing.expect(P.graph.x + P.graph.w <= L.panel.x + L.panel.w);
    try testing.expect(P.bar.y >= P.graph.y + P.graph.h);
    try testing.expect(P.graph.y >= L.panel.y and P.graph.y + P.graph.h <= L.panel.y + L.panel.h);
}

test "hit-testing: every drawn clip's centre resolves to that clip; buttons to themselves" {
    var f = try Fixture.init(testing.allocator, 30);
    defer f.deinit();
    testing.allocator.free(try f.frame(.{}));
    var clips: usize = 0;
    for (f.v.nodes.items) |n| switch (n.target) {
        .clip => {
            const r = n.rect.intersect(n.clip);
            if (r.w < 20) continue;
            clips += 1;
            try testing.expectEqualDeep(n.target, f.v.hitTest(r.x + r.w / 2, r.y + r.h / 2));
        },
        .mute, .solo, .arm, .play, .stop, .record, .loop_toggle => {
            if (n.rect.intersect(n.clip).h < n.rect.h) continue;
            try testing.expectEqualDeep(n.target, f.v.hitTest(n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2));
        },
        else => {},
    };
    try testing.expect(clips >= 20);
    // clip edges are trim handles
    const c = f.v.findNode(.{ .clip = f.p.tracks.items[0].clips.items[1].id }).?;
    try testing.expectEqualDeep(view.Target{ .clip_r = f.p.tracks.items[0].clips.items[1].id }, f.v.hitTest(c.rect.x + c.rect.w - 1, c.rect.y + 20));
    try testing.expectEqualDeep(view.Target{ .clip_l = f.p.tracks.items[0].clips.items[1].id }, f.v.hitTest(c.rect.x + 1, c.rect.y + 20));
}

test "track header buttons emit toggles; transport buttons and keys emit transport requests" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t1 = f.p.tracks.items[1].id;
    try f.click(.{ .mute = t1 }, .{});
    try f.click(.{ .arm = t1 }, .{});
    try f.click(.play, .{});
    try f.click(.record, .{});
    try f.click(.loop_toggle, .{});
    try f.ev(.{ .key = .{ .key = .space } });
    try f.ev(.{ .key = .{ .key = .z, .mods = .{ .cmd = true } } });
    try f.ev(.{ .key = .{ .key = .z, .mods = .{ .cmd = true, .shift = true } } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(f.p.tracks.items[1].mute and f.p.tracks.items[1].arm);
    try testing.expectEqual(@as(usize, 8), r.len);
    try testing.expectEqual(T.Transport.play, r[2].transport);
    try testing.expectEqual(T.Transport.record, r[3].transport);
    try testing.expectEqual(T.Transport.toggle_loop, r[4].transport);
    try testing.expectEqual(T.Transport.toggle_play, r[5].transport);
    try testing.expect(r[6] == .undo and r[7] == .redo);
    // ruler click locates (snapped to the beat); M5: on release, since a drag zooms
    const L = f.v.layout();
    try f.ev(.{ .pointer_down = .{ .x = L.lanes.x + 20 * 5 + 3, .y = L.ruler.y + 15 } });
    try f.ev(.{ .pointer_up = .{ .x = L.lanes.x + 20 * 5 + 3, .y = L.ruler.y + 15 } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expectEqual(@as(core.Tick, 5 * tpq), r2[0].transport.locate);
}

test "clip drag: move_clip per change, one coalesce key per drag, snaps, crosses tracks" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // starts at quarter 8
    const c = f.centre(.{ .clip = clip });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0] + 41, .y = c[1] } }); // +2.05 quarters → snaps to +2
    try f.ev(.{ .pointer_move = .{ .x = c[0] + 41, .y = c[1] + 48 * 2 } }); // two tracks down
    try f.ev(.{ .pointer_up = .{ .x = c[0] + 41, .y = c[1] + 48 * 2 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expectEqual(@as(usize, 3), r.len); // two moves, then the D152 drop (same step)
    try testing.expectEqual(r[0].edit.coalesce, r[1].edit.coalesce);
    try testing.expect(r[0].edit.coalesce != 0);
    try testing.expectEqual(r[0].edit.coalesce, r[2].arrange.group);
    try testing.expectEqual(core.arrange.Op.move, r[2].arrange.op);
    try testing.expectEqual(@as(core.Tick, 10 * tpq), r[0].edit.cmd.move_clip.start);
    const loc = f.p.findClip(clip).?;
    try testing.expectEqual(@as(usize, 2), loc.track);
    try testing.expectEqual(@as(core.Tick, 10 * tpq), f.p.tracks.items[2].clips.items[loc.clip].start);
    try testing.expectEqual(clip, f.v.sel_clip.?);
    // a second drag gets a different key (separate undo step)
    gpa.free(try f.frame(.{}));
    const c2 = f.centre(.{ .clip = clip });
    try f.ev(.{ .pointer_down = .{ .x = c2[0], .y = c2[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c2[0] + 20, .y = c2[1] } });
    try f.ev(.{ .pointer_up = .{ .x = c2[0] + 20, .y = c2[1] } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expect(r2[0].edit.coalesce != r[0].edit.coalesce);
}

test "trim: right edge changes length (clamped to media), left edge moves start and offset" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // q8..q16, offset 48000 (1 s)
    var n = f.v.findNode(.{ .clip_r = clip }).?;
    try f.ev(.{ .pointer_down = .{ .x = n.rect.x + 3, .y = n.rect.y + 20 } });
    try f.ev(.{ .pointer_up = .{ .x = n.rect.x + 3 - 40, .y = n.rect.y + 20 } }); // −2 quarters
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(core.Tick, 6 * tpq), f.p.tracks.items[0].clips.items[1].length);
    n = f.v.findNode(.{ .clip_l = clip }).?;
    try f.ev(.{ .pointer_down = .{ .x = n.rect.x + 3, .y = n.rect.y + 20 } });
    try f.ev(.{ .pointer_up = .{ .x = n.rect.x + 3 - 100, .y = n.rect.y + 20 } }); // −5 q, but only 1 s = 2 q of media before
    gpa.free(try f.frame(.{}));
    const c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(@as(core.Tick, 6 * tpq), c.start);
    try testing.expectEqual(@as(u64, 0), c.offset);
    try testing.expectEqual(@as(core.Tick, 8 * tpq), c.length); // end unchanged at q14
}

test "view modes: V global, Shift+V clip override, Alt+V track override (D49)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[1].id;
    const clip = f.p.tracks.items[1].clips.items[0].id;
    try f.ev(.{ .key = .{ .key = .v } });
    try f.click(.{ .clip = clip }, .{});
    try f.ev(.{ .key = .{ .key = .v, .mods = .{ .shift = true } } });
    try f.ev(.{ .key = .{ .key = .v, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .track_header = tr }, .{});
    for (0..3) |_| try f.ev(.{ .key = .{ .key = .v, .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    // V again repeats from the updated project each frame
    try testing.expectEqual(core.ViewMode.three_band, f.p.view_mode);
    try testing.expectEqual(@as(?core.ViewMode, .rainbow), f.p.tracks.items[1].clips.items[0].view_mode);
    try testing.expectEqual(@as(?core.ViewMode, .three_band), f.p.tracks.items[1].view_mode);
    try testing.expectEqual(core.ViewMode.rainbow, f.p.effectiveViewMode(&f.p.tracks.items[1], &f.p.tracks.items[1].clips.items[0]));
    try testing.expectEqual(core.ViewMode.three_band, f.p.effectiveViewMode(&f.p.tracks.items[1], &f.p.tracks.items[1].clips.items[1]));
    // cycle wraps back to inherit
    try testing.expectEqual(@as(?core.ViewMode, null), view.cycleOverride(.spectrogram));
}

/// D123: one gain gesture sequence (drag, ⇧ fine drag, double-click reset) in a look; the gains
/// after each step and the gain node's box.
const Gest = struct { g: [3]f32, box: draw.Rect, glass: usize };
fn gainGestures(skin: @TypeOf(@as(tk.Tokens, .{}).look.skin), aero: bool) !Gest {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.tok.look.skin = skin;
    if (aero) f.v.tok.look.aero.backdrop = .daylight;
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id;
    try f.click(.{ .clip = clip }, .{});
    gpa.free(try f.frame(.{}));
    const tgt: view.Target = .{ .clip_gain_bar = clip };
    const box = f.v.findNode(tgt).?.rect;
    const g = f.centre(tgt);
    var out: [3]f32 = undefined;
    try drag(&f, g, .{ g[0] - 30, g[1] }, .{});
    gpa.free(try f.frame(.{}));
    out[0] = f.p.tracks.items[0].clips.items[1].gain_db;
    try drag(&f, g, .{ g[0] + 30, g[1] }, .{ .shift = true });
    gpa.free(try f.frame(.{}));
    out[1] = f.p.tracks.items[0].clips.items[1].gain_db;
    // held mid-drag: in the glass looks the bubble is drawn there (one more glass instance)
    var rest_n: usize = 0;
    for (f.v.drawList()) |in| rest_n += @intFromBool(draw.kindOf(in.kind) == .glass);
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    try f.ev(.{ .pointer_move = .{ .x = g[0] + 10, .y = g[1] } });
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    var glass_n: usize = 0;
    for (f.v.drawList()) |in| glass_n += @intFromBool(draw.kindOf(in.kind) == .glass);
    try f.ev(.{ .pointer_up = .{ .x = g[0] + 10, .y = g[1] } });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = g[0], .y = g[1] } });
    gpa.free(try f.frame(.{}));
    out[2] = f.p.tracks.items[0].clips.items[1].gain_db;
    return .{ .g = out, .box = box, .glass = glass_n - rest_n };
}

test "D123: the bubble slider changes only the drawing: clip gain drag, fine drag and reset match Classic in 3die and Aero" {
    // the clip bar's gain slider (the track headers here are Live-style number fields)
    const classic = try gainGestures(.studio, false);
    const die = try gainGestures(.die, false);
    const aero = try gainGestures(.studio, true);
    try testing.expectEqual(classic.g, die.g);
    try testing.expectEqual(classic.g, aero.g);
    try testing.expectEqual(classic.box, die.box);
    try testing.expectEqual(classic.box, aero.box);
    // Classic draws no glass; the glass looks exactly one: the held knob
    try testing.expectEqual(@as(usize, 0), classic.glass);
    try testing.expectEqual(@as(usize, 1), die.glass);
    try testing.expectEqual(@as(usize, 1), aero.glass);
    try testing.expect(classic.g[0] != 0 and classic.g[1] != classic.g[0] and classic.g[2] == 0);
}

test "gain/pan drags coalesce and stay in range; double-click resets (D193); delete removes the clip" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const g = f.centre(.{ .gain = t0 });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    for (1..20) |k| try f.ev(.{ .pointer_move = .{ .x = g[0] + @as(f32, @floatFromInt(k)) * 30, .y = g[1] } });
    try f.ev(.{ .pointer_up = .{ .x = g[0] + 600, .y = g[1] } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    for (r) |q| if (q == .edit) try testing.expectEqual(r[1].edit.coalesce, q.edit.coalesce); // r[0] = param_gesture begin (M3)
    try testing.expectEqual(view.gain_max, f.p.tracks.items[0].gain_db);
    const pn = f.centre(.{ .pan = t0 });
    try f.ev(.{ .pointer_down = .{ .x = pn[0], .y = pn[1] } });
    try f.ev(.{ .pointer_up = .{ .x = pn[0] - 500, .y = pn[1] } });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = g[0], .y = g[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, -1), f.p.tracks.items[0].pan);
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[0].gain_db);
    const clip = f.p.tracks.items[0].clips.items[0].id;
    try f.click(.{ .clip = clip }, .{});
    try f.ev(.{ .key = .{ .key = .delete } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(?core.project.Project.ClipLoc, null), f.p.findClip(clip));
}

test "D155: Width sits right under Pan; drag stays 0..200 %, coalesces; double-click resets to 100 %" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.track_scale = 1.5; // room for the third header line
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const pr = f.v.findNode(.{ .pan = t0 }).?.rect;
    const wr = f.v.findNode(.{ .width = t0 }).?.rect;
    try testing.expectEqual(pr.x, wr.x);
    try testing.expectEqual(pr.w, wr.w);
    try testing.expect(wr.y >= pr.y + pr.h and wr.y - (pr.y + pr.h) < 6);
    const w = f.centre(.{ .width = t0 });
    try f.ev(.{ .pointer_down = .{ .x = w[0], .y = w[1] } });
    for (1..20) |k| try f.ev(.{ .pointer_move = .{ .x = w[0] + @as(f32, @floatFromInt(k)) * 30, .y = w[1] } });
    try f.ev(.{ .pointer_up = .{ .x = w[0] + 600, .y = w[1] } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    var n_edits: usize = 0;
    for (r) |q| if (q == .edit) {
        try testing.expectEqual(r[1].edit.coalesce, q.edit.coalesce); // one undo step
        n_edits += 1;
    };
    try testing.expect(n_edits > 1);
    try testing.expectEqual(@as(f32, 2), f.p.tracks.items[0].width);
    try f.ev(.{ .pointer_down = .{ .x = w[0], .y = w[1] } });
    try f.ev(.{ .pointer_up = .{ .x = w[0] - 2000, .y = w[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[0].width);
    try f.ev(.{ .pointer_down = .{ .x = w[0], .y = w[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 1), f.p.tracks.items[0].width);
}

test "EQ v2 editor: double-click adds, drag, wheel Q/slope, band panel, menu, alt solo, bar, curves" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const Prov = struct {
        var curves: usize = 0;
        var frames: usize = 0;
        fn curve(_: ?*anyopaque, bands: *const [core.project.eq_bands]core.EqBand, _: f32, _: f64, freqs: []const f64, total: []f64, per: []f64) void {
            curves += 1;
            @memset(total, 0);
            @memset(per, 0);
            for (bands, 0..) |b, bi| {
                if (!b.on) continue;
                for (freqs, 0..) |fr, i| {
                    const v: f64 = if (@abs(@log(fr / b.freq_hz)) < 0.3) b.gain_db else 0;
                    per[bi * freqs.len + i] = v;
                    total[i] += v;
                }
            }
        }
        fn frame(_: ?*anyopaque, _: core.Id, _: *const core.project.EqConfig, cols: u16, _: bool, out: *T.EqFrame) bool {
            frames += 1;
            out.cols = cols;
            out.has_post = true;
            for (out.post[0..cols], 0..) |*x, i| x.* = -40 - @as(f32, @floatFromInt(i % 7));
            out.out_peak = .{ 0.5, 0.25 };
            return true;
        }
    };
    f.v.eq_provider = .{ .curve = Prov.curve, .frame = Prov.frame };
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .add_eq = tr }, .{});
    gpa.free(try f.frame(.{}));
    const dev = f.p.tracks.items[0].devices.items[0].id;
    gpa.free(try f.frame(.{}));
    const g = view.deviceParts(devices_ui.devLayout(&f.v, f.v.layout(), &f.p, dev)).graph;
    // double-click on the display adds a bell there
    try f.ev(.{ .pointer_down = .{ .x = view.graphX(g, 1000), .y = view.graphY(g, 4), .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = view.graphX(g, 1000), .y = view.graphY(g, 4) } });
    gpa.free(try f.frame(.{}));
    var b = f.p.tracks.items[0].devices.items[0].eq[0];
    try testing.expect(b.on and b.kind == .bell);
    try testing.expectApproxEqRel(@as(f32, 1000), b.freq_hz, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 4), b.gain_db, 0.15);
    // ... and at the far left edge a low cut
    try f.ev(.{ .pointer_down = .{ .x = g.x + 3, .y = view.graphY(g, 0), .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = g.x + 3, .y = view.graphY(g, 0) } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.EqBandKind.low_cut, f.p.tracks.items[0].devices.items[0].eq[1].kind);
    gpa.free(try f.frame(.{})); // nodes appear in the frame after the edit is applied
    // drag band 0 to 2 kHz / +6 dB
    const h = f.centre(.{ .eq_band = .{ .dev = dev, .band = 0 } });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = view.graphX(g, 2000), .y = view.graphY(g, 6) } });
    try f.ev(.{ .pointer_up = .{ .x = view.graphX(g, 2000), .y = view.graphY(g, 6) } });
    gpa.free(try f.frame(.{}));
    b = f.p.tracks.items[0].devices.items[0].eq[0];
    try testing.expectApproxEqRel(@as(f32, 2000), b.freq_hz, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 6), b.gain_db, 0.11);
    // wheel = Q on a bell, slope steps on a cut
    const h2 = f.centre(.{ .eq_band = .{ .dev = dev, .band = 0 } });
    try f.ev(.{ .scroll = .{ .x = h2[0], .y = h2[1], .dx = 0, .dy = -50 } });
    gpa.free(try f.frame(.{}));
    b = f.p.tracks.items[0].devices.items[0].eq[0];
    try testing.expect(b.q > 1.5 and b.q < 1.8);
    const hc = f.centre(.{ .eq_band = .{ .dev = dev, .band = 1 } });
    try f.ev(.{ .scroll = .{ .x = hc[0], .y = hc[1], .dx = 0, .dy = -3 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 18), f.p.tracks.items[0].devices.items[0].eq[1].slope_db);
    // the selected band (the cut, last touched) has its floating panel: shape chip cycles
    try f.click(.{ .eq_band = .{ .dev = dev, .band = 0 } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .eq_ctl = .{ .dev = dev, .band = 0, .ctl = @intFromEnum(view.eq.Ctl.freq) } }) != null);
    try f.click(.{ .eq_ctl = .{ .dev = dev, .band = 0, .ctl = @intFromEnum(view.eq.Ctl.place) } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.EqPlace.left, f.p.tracks.items[0].devices.items[0].eq[0].place);
    // gain knob: drag up 100 pt = +0.5 of the range (60 dB) → +30 clamps
    const kn = f.centre(.{ .eq_ctl = .{ .dev = dev, .band = 0, .ctl = @intFromEnum(view.eq.Ctl.gain) } });
    try f.ev(.{ .pointer_down = .{ .x = kn[0], .y = kn[1] } });
    try f.ev(.{ .pointer_move = .{ .x = kn[0], .y = kn[1] - 20 } });
    try f.ev(.{ .pointer_up = .{ .x = kn[0], .y = kn[1] - 20 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 12), f.p.tracks.items[0].devices.items[0].eq[0].gain_db, 0.05);
    // right-click: the band menu; pick "Notch"
    const h3 = f.centre(.{ .eq_band = .{ .dev = dev, .band = 0 } });
    try f.ev(.{ .pointer_down = .{ .x = h3[0], .y = h3[1], .button = .right } });
    try f.ev(.{ .pointer_up = .{ .x = h3[0], .y = h3[1] } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .eq_menu = .{ .dev = dev, .band = 0, .item = 5 } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.EqBandKind.notch, f.p.tracks.items[0].devices.items[0].eq[0].kind);
    // alt-drag a node: solo on, then off on release (requests, not edits)
    gpa.free(try f.frame(.{}));
    const h4 = f.centre(.{ .eq_band = .{ .dev = dev, .band = 1 } });
    try f.ev(.{ .pointer_down = .{ .x = h4[0], .y = h4[1], .mods = .{ .alt = true } } });
    const r1 = try f.frame(.{});
    defer gpa.free(r1);
    var solo_on = false;
    for (r1) |r| if (r == .eq_solo and r.eq_solo.band != null) {
        solo_on = true;
    };
    try testing.expect(solo_on);
    try f.ev(.{ .pointer_up = .{ .x = h4[0], .y = h4[1] } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    var solo_off = false;
    for (r2) |r| if (r == .eq_solo and r.eq_solo.band == null) {
        solo_off = true;
    };
    try testing.expect(solo_off);
    // bottom bar: phase mode cycles, display range cycles
    try f.click(.{ .eq_cfg = .{ .dev = dev, .ctl = @intFromEnum(view.eq.Cfg.phase) } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.EqPhase.natural, f.p.tracks.items[0].devices.items[0].eq_cfg.phase);
    try f.click(.{ .eq_cfg = .{ .dev = dev, .ctl = @intFromEnum(view.eq.Cfg.display) } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 30), f.p.tracks.items[0].devices.items[0].eq_cfg.display_db);
    // double-click a node removes the band
    gpa.free(try f.frame(.{}));
    const h5 = f.centre(.{ .eq_band = .{ .dev = dev, .band = 1 } });
    try f.ev(.{ .pointer_down = .{ .x = h5[0], .y = h5[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = h5[0], .y = h5[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.p.tracks.items[0].devices.items[0].eq[1].on);
    // providers were used; the meter has the frame's peak
    try testing.expect(Prov.curves >= 2 and Prov.frames >= 2);
    try testing.expect(view.eq.state(&f.v, dev).?.meter[0] > -7);
    // MCP tree: nodes, panel and bar carry ids
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const tree = aw.written();
    try testing.expect(std.mem.indexOf(u8, tree, ".band.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, tree, ".bar.phase\"") != null);
}

test "file drop → import request with track, snapped tick and stable paths" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    var path_buf = "/tmp/a.wav".*;
    try f.ev(.{ .file_drop = .{ .x = L.lanes.x + 20 * 4 + 2, .y = L.arr.y + 48 + 10, .paths = &.{&path_buf} } });
    path_buf[5] = 'X'; // caller's buffer may change: the queue holds a copy
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expectEqual(f.p.tracks.items[1].id, r[0].import.track.?);
    try testing.expectEqual(@as(core.Tick, 4 * tpq), r[0].import.at);
    try testing.expectEqualStrings("/tmp/a.wav", r[0].import.paths[0]);
    // below the last track → new track
    try f.ev(.{ .file_drop = .{ .x = L.lanes.x + 10, .y = L.arr.y + 48 * 3 + 20, .paths = &.{"/tmp/b.wav"} } });
    const r2 = try f.frame(.{});
    defer gpa.free(r2);
    try testing.expectEqual(@as(?core.Id, null), r2[0].import.track);
}

test "tree: valid JSON, stable ids, off-screen clips present, states reflect model" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 40);
    defer f.deinit();
    _ = try f.p.apply(gpa, .{ .set_track_solo = .{ .track = f.p.tracks.items[2].id, .on = true } });
    _ = try f.p.apply(gpa, .{ .set_view_mode = .{ .target = .clip, .id = f.p.tracks.items[2].clips.items[0].id, .mode = .spectrogram } });
    const meters = [_]T.Meter{ .{ .peak = .{ 0.5, 0.25 } }, .{} };
    gpa.free(try f.frame(.{ .playing = true, .playhead = 3 * tpq, .meters = &meters, .loop_on = true, .loop_start = 0, .loop_end = 16 * tpq }));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const js = aw.written();
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, js, .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    var ids = std.StringHashMap(std.json.Value).init(gpa);
    defer ids.deinit();
    for (nodes) |n| try ids.put(n.object.get("id").?.string, n);
    try testing.expectEqual(nodes.len, ids.count()); // ids unique
    var b: [96]u8 = undefined;
    const t2 = f.p.tracks.items[2];
    const solo = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.header.solo", .{t2.id})).?;
    try testing.expect(solo.object.get("states").?.object.get("checked").?.bool);
    const c0 = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.clip.{d}", .{ t2.id, t2.clips.items[0].id })).?;
    try testing.expectEqualStrings("spectrogram", c0.object.get("states").?.object.get("view_override").?.string);
    const last = f.p.tracks.items[39];
    const off = ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.clip.{d}", .{ last.id, last.clips.items[0].id })).?;
    try testing.expect(!off.object.get("states").?.object.get("visible").?.bool);
    try testing.expect(ids.get("transport.play").?.object.get("states").?.object.get("checked").?.bool);
    try testing.expect(ids.get("arrangement.loop") != null);
    try testing.expectEqualStrings("rainbow", ids.get("app").?.object.get("states").?.object.get("view_mode").?.string);

    // filters: visible only, and one subtree
    var vw: std.Io.Writer.Allocating = .init(gpa);
    defer vw.deinit();
    try f.v.writeTree(&vw.writer, &f.p, .{ .visible_only = true });
    const vp = try std.json.parseFromSlice(std.json.Value, gpa, vw.written(), .{});
    defer vp.deinit();
    const vn = vp.value.object.get("nodes").?.array.items;
    try testing.expect(vn.len < nodes.len / 2);
    for (vn) |n| try testing.expect(n.object.get("states").?.object.get("visible").?.bool);
    var rw: std.Io.Writer.Allocating = .init(gpa);
    defer rw.deinit();
    const root = try std.fmt.bufPrint(&b, "arrangement.track.{d}", .{t2.id});
    try f.v.writeTree(&rw.writer, &f.p, .{ .root = root });
    const rp = try std.json.parseFromSlice(std.json.Value, gpa, rw.written(), .{});
    defer rp.deinit();
    const rn = rp.value.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 1 + 1 + 3 + 4 + 2 + 4 + 1 + 1 + 1 + 4 + 1), rn.len); // track, header, M/S/R, gain/pan/width (D155)/meter, 2 clips + their fade handles, automation toggle (M3), kind (M4), height separator (M5), + LFO/Rnd/Env/Mac (UX audit F8), take lanes toggle (D69)
}

test "200-track frame: headless layout + draw-list cost" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 200);
    defer f.deinit();
    const t0 = core.rt.clockNs(8); // CLOCK_UPTIME_RAW
    for (0..50) |i| {
        f.v.scroll_y = @as(f32, @floatFromInt(i)) * 150;
        f.v.scroll_x = @as(f32, @floatFromInt(i)) * 10;
        gpa.free(try f.frame(.{ .playing = true }));
    }
    const per_frame_ms = @as(f64, @floatFromInt(core.rt.clockNs(8) - t0)) / 1e6 / 50;
    try testing.expect(per_frame_ms < 5); // Debug build; ReleaseFast numbers come from bench-ui
    try testing.expect(f.v.n_instances > 100);
}

// ---------------------------------------------------------------- M2

fn findReq(rs: []const T.Request, comptime tag: std.meta.Tag(T.Request)) ?T.Request {
    for (rs) |r| if (r == tag) return r;
    return null;
}

test "fades: corner handles drag fade in/out (bounded by length), double-click cycles the shape" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // 8 quarters long
    var h = f.centre(.{ .fade_in = clip });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = h[0] + 20, .y = h[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h[0] + 40, .y = h[1] } }); // +2 quarters
    gpa.free(try f.frame(.{}));
    var c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(2 * tpq, c.fade_in);
    h = f.centre(.{ .fade_out = clip });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h[0] - 400, .y = h[1] } }); // far past the fade-in: clamps
    gpa.free(try f.frame(.{}));
    c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(6 * tpq, c.fade_out);
    try testing.expect(c.fade_in + c.fade_out <= c.length);
    h = f.centre(.{ .fade_in = clip });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.FadeShape.s_curve, f.p.tracks.items[0].clips.items[1].fade_shape);
}

test "shaper lane: add (Cmd+Shift+L), activate, add/move/bend/delete points, chips" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.rows.all_hidden = true; // D192: the editor over the clips shows when the rows are folded away
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    try f.ev(.{ .key = .{ .key = .l, .mods = .{ .cmd = true, .shift = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].lanes.items.len);
    const lane = f.p.tracks.items[0].lanes.items[0].id;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .shape_select = lane }, .{});
    try f.click(.{ .shape_chip_rate = lane }, .{}); // quarter → eighth
    try f.click(.{ .shape_chip_rate = lane }, .{ .shift = true }); // back to quarter
    try f.click(.{ .shape_chip_rate = lane }, .{ .shift = true }); // → half
    try f.click(.{ .shape_chip_target = lane }, .{}); // volume → pan
    gpa.free(try f.frame(.{}));
    var s = f.p.tracks.items[0].lanes.items[0].shape;
    try testing.expectEqual(core.project.ShapeRate.half, s.rate);
    try testing.expectEqual(core.project.ShapeTarget.pan, s.target);
    // add a point in the middle of a cycle, low; then drag it up
    const area = f.v.findNode(.{ .shape_area = lane }).?.rect;
    const cyc_w: f32 = 2 * 20; // half note at 20 pt per quarter
    const x = area.x + cyc_w * 3 + cyc_w / 2; // 4th cycle, u = 0.5
    try f.ev(.{ .pointer_down = .{ .x = x, .y = area.y + area.h * 0.75 } });
    try f.ev(.{ .pointer_move = .{ .x = x + 4, .y = area.y + area.h * 0.25 } });
    try f.ev(.{ .pointer_up = .{ .x = x + 4, .y = area.y + area.h * 0.25 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    for (r) |q| try testing.expectEqual(r[0].edit.coalesce, q.edit.coalesce); // add + drag = one undo step
    s = f.p.tracks.items[0].lanes.items[0].shape;
    try testing.expectEqual(@as(u8, 3), s.n);
    try testing.expectApproxEqAbs(@as(f32, 0.6), s.points[1].x, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.75), s.points[1].y, 0.03);
    // alt-drag bends the segment ending at that point
    gpa.free(try f.frame(.{}));
    const ph = f.centre(.{ .shape_point = .{ .target = lane, .idx = 1 } });
    try f.ev(.{ .pointer_down = .{ .x = ph[0], .y = ph[1], .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_up = .{ .x = ph[0], .y = ph[1] - 30, .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.p.tracks.items[0].lanes.items[0].shape.points[1].bend, 0.01);
    // double-click deletes it; endpoints cannot be deleted
    try f.ev(.{ .pointer_down = .{ .x = ph[0], .y = ph[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 2), f.p.tracks.items[0].lanes.items[0].shape.n);
    gpa.free(try f.frame(.{}));
    const p0 = f.centre(.{ .shape_point = .{ .target = lane, .idx = 0 } });
    try f.ev(.{ .pointer_down = .{ .x = p0[0], .y = p0[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 2), f.p.tracks.items[0].lanes.items[0].shape.n);
    // on/off
    try f.click(.{ .shape_toggle = lane }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.p.tracks.items[0].lanes.items[0].on);
    // evaluator: bend shapes the segment, endpoints exact
    var sh: core.project.Shape = .{};
    sh.points[0] = .{ .x = 0, .y = 0 };
    sh.points[1] = .{ .x = 1, .y = 1, .bend = 0.5 };
    try testing.expectEqual(@as(f32, 0), @import("shaper_ui.zig").evalDefault(&sh, 0));
    try testing.expect(@import("shaper_ui.zig").evalDefault(&sh, 0.5) < 0.5);
}

test "clip-pinned lane draws over its clip and edits through the same editor" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.rows.all_hidden = true; // D192: the editor over the clips shows when the rows are folded away
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id;
    try f.click(.{ .clip = clip }, .{});
    try f.ev(.{ .key = .{ .key = .l, .mods = .{ .cmd = true, .shift = true } } });
    gpa.free(try f.frame(.{}));
    const lane = f.p.tracks.items[0].lanes.items[0];
    try testing.expectEqual(clip, lane.clip);
    gpa.free(try f.frame(.{}));
    try f.click(.{ .shape_select = lane.id }, .{});
    gpa.free(try f.frame(.{}));
    const area = f.v.findNode(.{ .shape_area = lane.id }).?.rect;
    try testing.expect(area.x >= f.v.findNode(.{ .clip = clip }).?.rect.x);
    try f.ev(.{ .pointer_down = .{ .x = area.x + 5, .y = area.y + area.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = area.x + 5, .y = area.y + area.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 3), f.p.tracks.items[0].lanes.items[0].shape.n);
}

test "device panel: tabs, + Shaper, shaper editor depth/phase/points" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .add_eq = tr }, .{});
    try f.click(.{ .add_shaper = tr }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].devices.items.len);
    const sh = f.p.tracks.items[0].devices.items[1].id;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .device_tab = sh }, .{});
    gpa.free(try f.frame(.{}));
    const d = f.v.findNode(.{ .shape_depth = sh }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = d.x + d.w - 1, .y = d.y + 5 } });
    try f.ev(.{ .pointer_up = .{ .x = d.x + d.w / 2 - 1, .y = d.y + 5 } }); // −50 %
    const g = f.v.findNode(.{ .shape_area = sh }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = g.x + g.w * 0.25, .y = g.y + g.h - 0.5 } }); // point at (0.25, ~0)
    try f.ev(.{ .pointer_up = .{ .x = g.x + g.w * 0.25, .y = g.y + g.h - 0.5 } });
    try f.click(.{ .eq_bypass = sh }, .{});
    gpa.free(try f.frame(.{}));
    const dv = f.p.tracks.items[0].devices.items[1];
    try testing.expectApproxEqAbs(@as(f32, 0.5), dv.shape.depth, 0.01);
    try testing.expectEqual(@as(u8, 3), dv.shape.n);
    try testing.expectApproxEqAbs(@as(f32, 0.25), dv.shape.points[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0), dv.shape.points[1].y, 0.01);
    try testing.expect(dv.bypass);
}

const FakeParams = struct {
    const names = [_][]const u8{ "Cutoff", "Resonance", "Drive", "Mix" };
    fn count(_: ?*anyopaque, _: core.Id) u32 {
        return 80;
    }
    fn get(_: ?*anyopaque, _: core.Id, i: u32) ?T.PluginParam {
        return .{ .id = 100 + i, .name = names[i % 4], .value = 0.5, .display = "50 %" };
    }
};

test "plugin panel: sandbox toggle, open editor, param drag gestures, paging, tree" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.plugin_params = .{ .count = FakeParams.count, .get = FakeParams.get };
    const tr = f.p.tracks.items[0].id;
    const dev = (try f.p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = Name.from("com.example.filter"), .name = Name.from("Filter") } })).created;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .plugin_sandbox = dev }, .{});
    try f.click(.{ .plugin_editor = dev }, .{});
    const b = f.v.findNode(.{ .plugin_param = .{ .dev = dev, .index = 2 } }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = b.x + b.w * 0.25, .y = b.y + 3 } });
    try f.ev(.{ .pointer_move = .{ .x = b.x + b.w * 0.5, .y = b.y + 3 } });
    try f.ev(.{ .pointer_up = .{ .x = b.x + b.w * 0.5, .y = b.y + 3 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(f.p.tracks.items[0].devices.items[0].plugin.sandbox);
    try testing.expectEqual(dev, findReq(r, .open_plugin_editor).?.open_plugin_editor.device);
    var gestures: [3]T.Gesture = undefined;
    var n: usize = 0;
    for (r) |q| if (q == .plugin_param) {
        try testing.expectEqual(@as(u32, 102), q.plugin_param.param);
        if (n < 3) gestures[n] = q.plugin_param.gesture;
        n += 1;
    };
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualSlices(T.Gesture, &.{ .begin, .change, .end }, &gestures);
    try testing.expectApproxEqAbs(@as(f32, 0.75), r[r.len - 1].plugin_param.value, 0.01); // from 0.5, +a quarter of the bar (D193)
    // 80 params do not fit: scroll pages them; the tree has all of them
    try f.ev(.{ .scroll = .{ .x = b.x, .y = b.y, .dx = 0, .dy = 3 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u32, 1), f.v.param_scroll);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "device_panel" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    var params: usize = 0;
    for (parsed.value.object.get("nodes").?.array.items) |nd| {
        if (std.mem.indexOf(u8, nd.object.get("id").?.string, ".param.") != null) params += 1;
    }
    try testing.expectEqual(@as(usize, 80), params);
}

const FakePalette = struct {
    var rev: u64 = 1;
    var last_query: [64]u8 = undefined;
    var last_len: usize = 0;
    fn query(_: ?*anyopaque, text: []const u8, sink: *const T.PaletteSink) void {
        @memcpy(last_query[0..text.len], text);
        last_len = text.len;
        sink.add(.{ .section = .action, .key = 1, .title = "Add track", .detail = "Cmd+T" });
        sink.add(.{ .section = .device, .key = 2, .title = "EQ" });
        sink.add(.{ .section = .sound, .key = 30, .title = "Kick 909", .detail = "by someone", .licence = .cc0, .duration_s = 1.2 });
        if (rev > 1) sink.add(.{ .section = .sound, .key = 31, .title = "Late result", .licence = .cc_by_nc, .duration_s = 65 });
    }
    fn revision(_: ?*anyopaque) u64 {
        return rev;
    }
};

test "3die orb launcher: hold the hub, drag toward a dot, release runs it; ←/→ walk the ring (D79)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    FakePalette.rev = 1;
    f.v.palette_provider = .{ .query = FakePalette.query, .revision = FakePalette.revision };
    f.v.tok.look.skin = .die;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .track_header = f.p.tracks.items[1].id }, .{});
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(@import("palette.zig").orbShown(&f.v));
    try testing.expect(f.v.pal.items.items.len >= 8); // empty query: actions + results, ring of 8
    // keys: → / ← walk the ring and wrap
    try f.ev(.{ .key = .{ .key = .left } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u32, 7), f.v.pal.sel);
    try f.ev(.{ .key = .{ .key = .right } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u32, 0), f.v.pal.sel);
    try f.ev(.{ .key = .{ .key = .right } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u32, 1), f.v.pal.sel);
    // hold the hub, drag down (dot 4 of 8 sits at 6 o'clock), release: runs that result
    const want = f.v.pal.items.items[4];
    const hub = f.centre(.palette_orb);
    try f.ev(.{ .pointer_down = .{ .x = hub[0], .y = hub[1] } });
    try f.ev(.{ .pointer_move = .{ .x = hub[0] + 2, .y = hub[1] + 30 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u32, 4), f.v.pal.sel); // the pick lights while dragging
    try f.ev(.{ .pointer_up = .{ .x = hub[0] + 2, .y = hub[1] + 30 } });
    var r = try f.frame(.{});
    // UI-local actions run in the view; the rest become a palette_run request. Either way it closes.
    if (findReq(r, .palette_run)) |q| {
        try testing.expectEqual(want.key, q.palette_run.key);
        try testing.expectEqual(want.section, q.palette_run.section);
    }
    try testing.expect(!f.v.pal.open);
    gpa.free(r);
    // a tiny drag (inside the dead zone) runs nothing
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const hub2 = f.centre(.palette_orb);
    try f.ev(.{ .pointer_down = .{ .x = hub2[0], .y = hub2[1] } });
    try f.ev(.{ .pointer_move = .{ .x = hub2[0] + 4, .y = hub2[1] } });
    try f.ev(.{ .pointer_up = .{ .x = hub2[0] + 4, .y = hub2[1] } });
    r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(findReq(r, .palette_run) == null);
    try testing.expect(f.v.pal.open);
}

test "cmd-K palette: type, navigate, preview sounds (online scope), run, async refresh, drag onto a track" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    FakePalette.rev = 1;
    // legacy unscoped provider: the UI filters by scope itself
    f.v.palette_provider = .{ .query = FakePalette.query, .revision = FakePalette.revision };
    gpa.free(try f.frame(.{}));
    const tr1 = f.p.tracks.items[1].id;
    try f.click(.{ .track_header = tr1 }, .{}); // the open palette's backdrop would close it
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .text = .{ .text = "kick" } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pal.open);
    try testing.expectEqualStrings("kick", FakePalette.last_query[0..FakePalette.last_len]);
    try testing.expectEqual(@as(usize, 2), f.v.pal.items.items.len); // D50: no online sounds in All
    // ⌘6 → online sounds; selecting a sound previews it
    try f.ev(.{ .key = .{ .key = .digit6, .mods = .{ .cmd = true } } });
    var r = try f.frame(.{});
    try testing.expectEqual(T.PaletteScope.online, f.v.pal.scope);
    try testing.expectEqual(@as(usize, 1), f.v.pal.items.items.len);
    try testing.expectEqual(@as(u64, 30), findReq(r, .preview).?.preview.key);
    gpa.free(r);
    // async results arrive (revision bump) → re-query keeps the selection
    FakePalette.rev = 2;
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.v.pal.items.items.len);
    try testing.expectEqual(@as(u32, 0), f.v.pal.sel);
    try f.ev(.{ .key = .{ .key = .enter } });
    r = try f.frame(.{});
    const run = findReq(r, .palette_run).?.palette_run;
    try testing.expectEqual(@as(u64, 30), run.key);
    try testing.expectEqual(T.PaletteSection.sound, run.section);
    try testing.expectEqual(tr1, run.track.?);
    try testing.expect(findReq(r, .preview_stop) != null);
    try testing.expect(!f.v.pal.open);
    gpa.free(r);
    // drag an online result onto track 3 at bar 3
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .text = .{ .text = "o:" } });
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const it = f.centre(.{ .palette_item = 1 });
    const L = f.v.layout();
    const tx = L.lanes.x + 20 * 8 + 2;
    const ty = L.arr.y + 48 * 2 + 10;
    try f.ev(.{ .pointer_down = .{ .x = it[0], .y = it[1] } });
    try f.ev(.{ .pointer_move = .{ .x = tx, .y = ty } });
    try f.ev(.{ .pointer_up = .{ .x = tx, .y = ty } });
    r = try f.frame(.{});
    defer gpa.free(r);
    const drop = findReq(r, .palette_drop).?.palette_drop;
    try testing.expectEqual(@as(u64, 31), drop.key);
    try testing.expectEqual(f.p.tracks.items[2].id, drop.track.?);
    try testing.expectEqual(@as(core.Tick, 8 * tpq), drop.at);
    // tree while open (online scope): palette, field, 6 chips, 2 items; licence on the item
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .text = .{ .text = "o:" } });
    gpa.free(try f.frame(.{}));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "palette" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 2 + 6 + 2), nodes.len);
    try testing.expectEqualStrings("online", nodes[0].object.get("states").?.object.get("scope").?.string);
    try testing.expectEqualStrings("cc_by_nc", nodes[nodes.len - 1].object.get("value").?.object.get("licence").?.string);
    try f.ev(.{ .key = .{ .key = .escape } }); // scoped: first Esc → All
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pal.open);
    try testing.expectEqual(T.PaletteScope.all, f.v.pal.scope);
    try f.ev(.{ .key = .{ .key = .escape } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.pal.open);
}

test "presence: peer cursors, selection outlines, chips in the tree; share and join dialogs" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    const sel = [_]core.Id{f.p.tracks.items[1].clips.items[0].id};
    const peers = [_]T.Peer{
        .{ .id = 7, .name = "Ana", .color = 2, .cursor = .{ .track = f.p.tracks.items[1].id, .tick = 6 * tpq }, .selected_clips = &sel },
        .{ .id = 9, .name = "Bo", .color = 5, .selected_track = f.p.tracks.items[3].id, .idle = true },
    };
    gpa.free(try f.frame(.{}));
    const before = f.v.n_instances;
    f.pres = .{ .peers = &peers };
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.n_instances >= before + 4 + 4 + 2 + 2); // outlines, cursor, chip
    try testing.expect(f.v.findNode(.{ .peer = 7 }) != null);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "presence" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 2), nodes.len);
    try testing.expectEqualStrings("Ana", nodes[0].object.get("name").?.string);
    try testing.expect(nodes[1].object.get("states").?.object.get("idle").?.bool);
    // local presence: pointer over track 3 lanes
    const L = f.v.layout();
    try f.ev(.{ .pointer_move = .{ .x = L.lanes.x + 40, .y = L.arr.y + 48 * 2 + 24 } });
    gpa.free(try f.frame(.{}));
    const lp = f.v.localPresence();
    try testing.expectEqual(f.p.tracks.items[2].id, lp.cursor.?.track);
    try testing.expectEqual(@as(core.Tick, 2 * tpq), lp.cursor.?.tick);
    // D103 Collaborate dialog: join a project by code (paste with a newline), Enter → join request
    try f.click(.collab_button, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Dialog.collab, f.v.dialog);
    try f.ev(.{ .text = .{ .text = "3daw:xyz\n" } });
    try f.ev(.{ .key = .{ .key = .enter } });
    var r0 = try f.frame(.{});
    try testing.expectEqualStrings("3daw:xyz", findReq(r0, .join).?.join.ticket);
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
    gpa.free(r0);
    // … or share this project: start → request; with a ticket → copy
    try f.click(.collab_button, .{});
    gpa.free(try f.frame(.{}));
    r0 = try f.frame(.{});
    gpa.free(r0);
    try f.click(.dialog_start, .{});
    var r = try f.frame(.{});
    try testing.expect(findReq(r, .share) != null);
    gpa.free(r);
    f.pres = .{ .peers = &peers, .sharing = true, .ticket = "3daw:abc123" };
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try f.click(.dialog_copy, .{});
    r = try f.frame(.{});
    try testing.expectEqualStrings("3daw:abc123", findReq(r, .copy_text).?.copy_text.text);
    gpa.free(r);
    // connected: the Collab button shows the peers; the dialog offers Chat and Leave
    try testing.expectEqual(view.Dialog.collab, f.v.dialog);
    try testing.expect(f.v.findNode(.chat_button) != null);
    try f.click(.dialog_stop, .{});
    r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(findReq(r, .leave_session) != null);
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
}

test "collab polish: playheads, view bands, media waits, follow, chat panel, link chip" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    const c0 = f.p.tracks.items[1].clips.items[0];
    const peers = [_]T.Peer{
        .{ .id = 7, .name = "Ana", .color = 2, .playhead = 8 * tpq, .playing = true, .view = .{ .start = 16 * tpq, .end = 48 * tpq, .track = f.p.tracks.items[2].id, .ppq = 30 }, .selected_track = f.p.tracks.items[0].id },
    };
    const waits = [_]T.MediaWait{.{ .id = c0.media, .state = .fetching, .done = 30, .total = 100 }};
    const chat = [_]T.ChatLine{.{ .name = "Ana", .color = 2, .ts_ms = 1_700_000_000_000, .text = "hi" }};
    gpa.free(try f.frame(.{}));
    const before = f.v.n_instances;
    f.pres = .{ .peers = &peers, .sharing = true, .media = &waits, .chat = &chat, .unread = 1, .link = .reconnecting, .pending = 3 };
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.n_instances > before + 6); // playhead + flag, band, stripes, chat button, badge, link chip
    try testing.expect(f.v.findNode(.chat_button) != null);
    try testing.expect(f.v.findNode(.link_chip) != null);
    // the tree tells what is drawn
    {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        const t = aw.written();
        try testing.expect(std.mem.indexOf(u8, t, "\"playhead\":5644800") != null);
        try testing.expect(std.mem.indexOf(u8, t, "Reconnecting… · 3 changes queued") != null);
        try testing.expect(std.mem.indexOf(u8, t, "\"transport.peer.7\"") != null);
    }
    // follow: click the avatar → the view takes Ana's zoom and range; scrolling ends it
    try f.click(.{ .peer = 7 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(?u64, 7), f.v.follow);
    try testing.expectEqual(@as(f32, 30), f.v.ppq);
    try testing.expectApproxEqAbs(@as(f32, 16 * 30), f.v.scroll_x, 0.01);
    try testing.expect(f.v.findNode(.follow_chip) != null);
    try f.ev(.{ .key = .{ .key = .escape } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(?u64, null), f.v.follow);
    try f.click(.{ .peer = 7 }, .{});
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    try f.ev(.{ .scroll = .{ .x = L.lanes.x + 50, .y = L.arr.y + 20, .dx = 40, .dy = 0 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(?u64, null), f.v.follow);
    // chat panel: opens alone (not the Join dialog), marks read, Enter sends, Tab → notes
    try f.click(.chat_button, .{});
    var r = try f.frame(.{});
    try testing.expectEqual(view.Dialog.chat, f.v.dialog);
    try testing.expect(findReq(r, .chat_seen) != null);
    gpa.free(r);
    try testing.expect(f.v.findNode(.dialog_join) == null);
    try f.ev(.{ .text = .{ .text = "Ž-pad next?" } });
    try f.ev(.{ .key = .{ .key = .enter } });
    r = try f.frame(.{});
    try testing.expectEqualStrings("Ž-pad next?", findReq(r, .chat_send).?.chat_send.text);
    gpa.free(r);
    try f.ev(.{ .key = .{ .key = .tab } });
    try f.ev(.{ .text = .{ .text = "Key F" } });
    try f.ev(.{ .key = .{ .key = .backspace } });
    try f.ev(.{ .key = .{ .key = .escape } }); // closing saves dirty notes
    r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expectEqualStrings("Key ", findReq(r, .notes_set).?.notes_set.text);
    try testing.expectEqual(view.Dialog.none, f.v.dialog);
}

test "layout at several window sizes: transport at y=0, header column at x=0, panel at the bottom (tree bounds)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    const sizes = [_][3]f32{ .{ 1440, 900, 2 }, .{ 2000, 1260, 2 }, .{ 900, 600, 1 }, .{ 2560, 1440, 1 }, .{ 3008, 1692, 2 } };
    for (sizes) |sz| {
        f.v.resize(sz[0], sz[1], sz[2]);
        gpa.free(try f.frame(.{}));
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
        defer parsed.deinit();
        var b: [64]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&b, "arrangement.track.{d}.header", .{f.p.tracks.items[0].id});
        var seen: usize = 0;
        for (parsed.value.object.get("nodes").?.array.items) |n| {
            const id = n.object.get("id").?.string;
            const bb = n.object.get("bounds").?.array.items;
            const x = bb[0].float;
            const y = bb[1].float;
            const w = bb[2].float;
            const h = bb[3].float;
            if (std.mem.eql(u8, id, "transport")) {
                try testing.expectEqual(@as(f64, 0), x);
                try testing.expectEqual(@as(f64, 0), y);
                try testing.expectEqual(@as(f64, sz[0]), w);
                seen += 1;
            } else if (std.mem.eql(u8, id, hdr)) {
                try testing.expectEqual(@as(f64, 0), x);
                try testing.expectEqual(@as(f64, view.Layout.top_h + view.Layout.ruler_h), y);
                seen += 1;
            } else if (std.mem.eql(u8, id, "device_panel")) {
                try testing.expectEqual(@as(f64, sz[1]), y + h); // flush with the bottom edge
                try testing.expectEqual(@as(f64, sz[0]), w);
                seen += 1;
            }
        }
        try testing.expectEqual(@as(usize, 3), seen);
        // and the draw list's background covers exactly the window, in pixels
        const bg = f.v.drawList()[0];
        try testing.expectEqual(@as(f32, 0), bg.rect[0]);
        try testing.expectEqual(@as(f32, 0), bg.rect[1]);
        try testing.expectEqual(sz[0] * sz[2], bg.rect[2]);
        try testing.expectEqual(sz[1] * sz[2], bg.rect[3]);
    }
}

test "B1: status message in the transport bar + tree; revealTrack; typed text via inject drives cmd-K" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 60);
    defer f.deinit();
    var msg_buf = "Imported Set.als: 12 tracks, 3 devices skipped".*;
    gpa.free(try f.frame(.{ .message = &msg_buf, .severity = .warn }));
    msg_buf[0] = 'X'; // the UI keeps its own copy
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "transport.status" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const n = parsed.value.object.get("nodes").?.array.items[0].object;
    try testing.expectEqualStrings("Imported Set.als: 12 tracks, 3 devices skipped", n.get("value").?.object.get("current").?.string);
    try testing.expectEqualStrings("warn", n.get("value").?.object.get("severity").?.string);
    try testing.expect(n.get("states").?.object.get("visible").?.bool);
    const sr = view.statusRect(f.v.layout());
    try testing.expect(sr.x + sr.w <= 1440 - 392 - 12); // never under Share/Join

    // reveal track 50 (off-screen): selected, scrolled into view, devices panel follows it
    const t50 = f.p.tracks.items[50].id;
    try testing.expect(f.v.revealTrack(&f.p, t50));
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(t50, f.v.sel_track.?);
    const hdr = f.v.findNode(.{ .track_header = t50 }).?;
    const L = f.v.layout();
    try testing.expect(hdr.rect.y >= L.arr.y and hdr.rect.y + hdr.rect.h <= L.arr.y + L.arr.h);
    try testing.expect(f.v.findNode(.{ .add_eq = t50 }) != null); // device panel shows that track
    try testing.expect(!f.v.revealTrack(&f.p, 999_999));

    // MCP-style typing: Cmd+K then injected text events (several, as a ui_type tool would send)
    try f.v.inject(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.v.inject(.{ .text = .{ .text = "dr" } });
    try f.v.inject(.{ .text = .{ .text = "um" } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqualStrings("drum", f.v.pal.query());
    try f.v.inject(.{ .key = .{ .key = .backspace } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqualStrings("dru", f.v.pal.query());
}

// ---------------------------------------------------------------- D50 Spotlight-style ⌘K

const ScopedPalette = struct {
    var last_scope: T.PaletteScope = .all;
    var last_text: [64]u8 = undefined;
    var last_len: usize = 0;
    var calls: usize = 0;
    /// Deliberately misbehaves: returns online sounds for every scope (the UI must drop them).
    fn query(_: ?*anyopaque, text: []const u8, scope: T.PaletteScope, sink: *const T.PaletteSink) void {
        last_scope = scope;
        @memcpy(last_text[0..text.len], text);
        last_len = text.len;
        calls += 1;
        sink.add(.{ .section = .sound, .key = 900, .title = "Online kick", .licence = .cc0, .duration_s = 2 });
        sink.add(.{ .section = .sample, .key = 500, .title = "kick_01.wav", .score = 0.4 });
        sink.add(.{ .section = .track, .key = 100, .title = "Kick", .score = 0.9 });
        sink.add(.{ .section = .action, .key = 1, .title = "Add track", .score = 0.2 });
        sink.add(.{ .section = .clip, .key = 300, .title = "Kick 3", .score = 0.5 });
        sink.add(.{ .section = .device, .key = 2, .title = "EQ", .score = 0.1 });
        sink.add(.{ .section = .plugin, .key = 3, .title = "Kickstart", .score = 0.3 });
    }
    fn revision(_: ?*anyopaque) u64 {
        return 1;
    }
};

test "D50: default scope All = local only, grouped by section, best match first as TOP HIT" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.palette_provider = .{ .query_scoped = ScopedPalette.query, .revision = ScopedPalette.revision };
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .text = .{ .text = "kick" } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.all, ScopedPalette.last_scope);
    const items = f.v.pal.items.items;
    try testing.expectEqual(@as(usize, 6), items.len); // the online sound is dropped
    for (items) |it| try testing.expect(it.section != .sound);
    try testing.expect(f.v.pal.top_hit);
    try testing.expectEqual(@as(u64, 100), items[0].key); // highest score
    const order = [_]T.PaletteSection{ .track, .action, .clip, .device, .plugin, .sample };
    for (order, 0..) |sec, i| try testing.expectEqual(sec, items[i].section);
    try testing.expect(!f.v.pal.chips_visible); // typing only: chips stay hidden
}

test "D50: typed prefixes scope and are consumed; Backspace on empty returns to All" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.palette_provider = .{ .query_scoped = ScopedPalette.query, .revision = ScopedPalette.revision };
    gpa.free(try f.frame(.{}));
    const cases = [_]struct { []const u8, T.PaletteScope, T.PaletteSection }{
        .{ ">add", .actions, .action },
        .{ "@kick", .tracks, .track },
        .{ "\xEF\xBC\xA0kick", .tracks, .track }, // full-width at sign
        .{ "#eq", .devices, .device },
        .{ "s:kick", .samples, .sample },
        .{ "o:kick", .online, .sound },
    };
    for (cases) |cs| {
        try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
        try f.ev(.{ .text = .{ .text = cs[0] } });
        gpa.free(try f.frame(.{}));
        try testing.expectEqual(cs[1], f.v.pal.scope);
        try testing.expectEqual(cs[1], ScopedPalette.last_scope);
        const want_text = std.mem.trimStart(u8, cs[0][if (cs[0][0] == 0xEF) 3 else if (cs[0][1] == ':') 2 else 1..], "");
        try testing.expectEqualStrings(want_text, f.v.pal.query());
        try testing.expectEqualStrings(want_text, ScopedPalette.last_text[0..ScopedPalette.last_len]);
        for (f.v.pal.items.items) |it| try testing.expect(cs[1].admits(it.section));
        try testing.expect(f.v.pal.items.items.len >= 1);
        try testing.expect(!f.v.pal.top_hit); // top hit only in All
        try f.ev(.{ .key = .{ .key = .escape } }); // → All
        try f.ev(.{ .key = .{ .key = .escape } }); // → closed
        gpa.free(try f.frame(.{}));
        try testing.expect(!f.v.pal.open);
    }
    // prefix only at the start, and only while on All: "a>b" is plain text
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .text = .{ .text = "a>b" } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.all, f.v.pal.scope);
    try testing.expectEqualStrings("a>b", f.v.pal.query());
    // scoped + empty field: Backspace returns to All (text kept otherwise)
    for (0..3) |_| try f.ev(.{ .key = .{ .key = .backspace } });
    try f.ev(.{ .text = .{ .text = "#" } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.devices, f.v.pal.scope);
    try f.ev(.{ .key = .{ .key = .backspace } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.all, f.v.pal.scope);
    try testing.expect(f.v.pal.open);
}

test "D50: cmd-digit scoping, cmd-0 back to All; hover or click reveals chips; chips filter; tree states" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.palette_provider = .{ .query_scoped = ScopedPalette.query, .revision = ScopedPalette.revision };
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    const want = [_]T.PaletteScope{ .all, .actions, .devices, .tracks, .samples, .online };
    const keys = [_]T.Key{ .digit1, .digit2, .digit3, .digit4, .digit5, .digit6 };
    for (keys, want) |k, sc| {
        try f.ev(.{ .key = .{ .key = k, .mods = .{ .cmd = true } } });
        gpa.free(try f.frame(.{}));
        try testing.expectEqual(sc, f.v.pal.scope);
        try testing.expectEqual(sc, ScopedPalette.last_scope);
    }
    try f.ev(.{ .key = .{ .key = .digit0, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.all, f.v.pal.scope);

    // reopen: chips hidden; a mouse move outside the palette does nothing, over it reveals them
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pal.open and !f.v.pal.chips_visible);
    try testing.expect(f.v.findNode(.{ .palette_chip = .tracks }) == null);
    try f.ev(.{ .pointer_move = .{ .x = 5, .y = 890 } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.pal.chips_visible);
    const P = f.v.findNode(.palette).?.rect;
    try f.ev(.{ .pointer_move = .{ .x = P.x + 20, .y = P.y + 20 } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pal.chips_visible);
    // click a chip: filters; chips stay visible
    try f.click(.{ .palette_chip = .tracks }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.PaletteScope.tracks, f.v.pal.scope);
    for (f.v.pal.items.items) |it| try testing.expect(it.section == .track or it.section == .clip);
    try testing.expect(f.v.pal.chips_visible);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "palette" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const st = parsed.value.object.get("nodes").?.array.items[0].object.get("states").?.object;
    try testing.expectEqualStrings("tracks", st.get("scope").?.string);
    try testing.expect(st.get("chips_visible").?.bool);
    // a click inside the field also reveals chips on a fresh palette
    try f.ev(.{ .key = .{ .key = .escape } });
    try f.ev(.{ .key = .{ .key = .escape } });
    try f.ev(.{ .key = .{ .key = .k, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    const fld = f.v.findNode(.palette_field).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = fld.x + 30, .y = fld.y + 5 } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pal.chips_visible);
}

fn expectRect(want: Rect, got: Rect) !void {
    try testing.expectApproxEqAbs(want.x, got.x, 0.01);
    try testing.expectApproxEqAbs(want.y, got.y, 0.01);
    try testing.expectApproxEqAbs(want.w, got.w, 0.01);
    try testing.expectApproxEqAbs(want.h, got.h, 0.01);
}

test "D55: kit device panel reproduces deviceParts / shaperParts / pluginParts at several widths" {
    const devices = @import("devices_ui.zig");
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.plugin_params = .{ .count = FakeParams.count, .get = FakeParams.get };
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .add_eq = tr }, .{});
    try f.click(.{ .add_shaper = tr }, .{});
    gpa.free(try f.frame(.{}));
    const eq = f.p.tracks.items[0].devices.items[0].id;
    const sh = f.p.tracks.items[0].devices.items[1].id;
    const pl = (try f.p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = Name.from("com.example.filter"), .name = Name.from("Filter") } })).created;
    var b = f.p.tracks.items[0].devices.items[0].eq[2];
    b.on = true;
    _ = try f.p.apply(gpa, .{ .set_eq_band = .{ .device = eq, .band = 2, .value = b } });
    // M5: the three devices sit side by side in the rack; each part is computed from that
    // device's column (`devLayout`), selecting a device scrolls it into view
    for ([_]f32{ 1440, 1100, 760 }) |w| {
        f.v.resize(w, 900, 2);
        f.v.sel_device = eq;
        gpa.free(try f.frame(.{}));
        const L = devices.devLayout(&f.v, f.v.layout(), &f.p, eq);
        try testing.expect(L.panel.x >= 0 and L.panel.x + L.panel.w <= w + 0.01); // revealed
        const P = view.deviceParts(L);
        try expectRect(P.graph, f.v.findNode(.{ .eq_curve = eq }).?.rect);
        const band = f.p.tracks.items[0].devices.items[0].eq[2];
        try expectRect(view.bandHandle(P.graph, band), f.v.findNode(.{ .eq_band = .{ .dev = eq, .band = 2 } }).?.rect);
        try testing.expect(f.v.findNode(.{ .eq_band = .{ .dev = eq, .band = 0 } }) == null); // off: not hit
        try testing.expect(f.v.findNode(.{ .eq_cfg = .{ .dev = eq, .ctl = @intFromEnum(view.eq.Cfg.phase) } }).?.rect.y >= P.bar.y);
        f.v.sel_device = sh;
        gpa.free(try f.frame(.{}));
        const S = devices.shaperParts(devices.devLayout(&f.v, f.v.layout(), &f.p, sh));
        try expectRect(S.depth, f.v.findNode(.{ .shape_depth = sh }).?.rect);
        try expectRect(S.phase, f.v.findNode(.{ .shape_phase = sh }).?.rect);
        try expectRect(S.graph, f.v.findNode(.{ .shape_area = sh }).?.rect);
        try testing.expectApproxEqAbs(S.target_x + 16, f.v.findNode(.{ .shape_chip_target = sh }).?.rect.x, 0.01);
        try testing.expectApproxEqAbs(S.chips_y, f.v.findNode(.{ .shape_chip_rate = sh }).?.rect.y, 0.01);
        f.v.sel_device = pl;
        gpa.free(try f.frame(.{}));
        const PL = devices.devLayout(&f.v, f.v.layout(), &f.p, pl);
        try testing.expect(PL.panel.x >= 0 and PL.panel.x + PL.panel.w <= w + 0.01);
        const PP = devices.pluginParts(PL);
        try expectRect(PP.sandbox, f.v.findNode(.{ .plugin_sandbox = pl }).?.rect);
        try expectRect(PP.editor, f.v.findNode(.{ .plugin_editor = pl }).?.rect);
        const p0 = f.v.findNode(.{ .plugin_param = .{ .dev = pl, .index = 0 } }).?.rect;
        try testing.expectApproxEqAbs(PP.grid.x + 96, p0.x, 0.01);
        try testing.expect(p0.y >= PP.grid.y and p0.y + p0.h <= PP.grid.y + devices.row_h);
    }
}

const test_panel: [:0]const u8 =
    \\.{
    \\    .plugin = "com.example.filter",
    \\    .sections = .{
    \\        .{ .title = "Filter", .widgets = .{
    \\            .{ .knob = .{ .param = 100, .label = "Cutoff" } },
    \\            .{ .knob = .{ .param = 101 } },
    \\            .{ .xy = .{ .x = 100, .y = 101 } },
    \\        } },
    \\        .{ .title = "Env", .widgets = .{
    \\            .{ .curve = .{ .attack = 104, .decay = 105, .sustain = 106, .release = 107 } },
    \\        } },
    \\        .{ .title = "Out", .widgets = .{
    \\            .{ .slider = .{ .param = 108, .label = "Gain" } },
    \\            .{ .toggle = .{ .param = 109, .label = "Mono" } },
    \\            .{ .menu = .{ .param = 110, .label = "Mode" } },
    \\            .{ .knob = .{ .param = 111 } }, .{ .knob = .{ .param = 112 } }, .{ .knob = .{ .param = 113 } },
    \\        } },
    \\    },
    \\}
;

test "D55/D53: ZON panel replaces the generic grid, reflows by width, widgets emit param gestures" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.plugin_params = .{ .count = FakeParams.count, .get = FakeParams.get };
    const tr = f.p.tracks.items[0].id;
    const dev = (try f.p.apply(gpa, .{ .add_plugin = .{ .track = tr, .format = .clap, .uid = Name.from("com.example.filter"), .name = Name.from("Filter") } })).created;
    try f.v.panels.set("com.example.filter", test_panel);
    gpa.free(try f.frame(.{}));
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .plugin_param = .{ .dev = dev, .index = 0 } }) == null); // no generic grid
    var idb: [96]u8 = undefined;
    var rows_at: [3]usize = undefined;
    for ([_]f32{ 1440, 760, 400 }, 0..) |w, wi| {
        f.v.resize(w, 900, 2);
        gpa.free(try f.frame(.{}));
        const L = f.v.layout();
        var rects: [3]Rect = undefined;
        for (0..3) |si| {
            const el = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.panel.{d}", .{ dev, si }), null).?;
            rects[si] = view.LK.rectOf(el);
            try testing.expect(rects[si].x >= L.panel.x + 12 - 0.01 and rects[si].x + rects[si].w <= L.panel.x + L.panel.w - 12 + 0.01);
        }
        for (0..3) |a| for (a + 1..3) |c| try testing.expect(rects[a].intersect(rects[c]).w <= 0 or rects[a].intersect(rects[c]).h <= 0);
        var ys: usize = 1;
        if (rects[1].y != rects[0].y) ys += 1;
        if (rects[2].y != rects[1].y) ys += 1;
        rows_at[wi] = ys;
        // every widget inside its section (wrapping, not overflowing)
        const out = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.panel.2.5", .{dev}), null).?;
        try testing.expect(view.LK.rectOf(out).x + 40 <= rects[2].x + rects[2].w + 0.01);
    }
    // 1440: side by side; 760: Out wraps to its own row; 400: stacked, Out wraps its widgets
    try testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, &rows_at);

    // knob drag → begin/change/end on param 100; toggle click flips it; xy → both params
    f.v.resize(1440, 900, 2);
    gpa.free(try f.frame(.{}));
    const kc = f.centre(.{ .panel_param = .{ .dev = dev, .param = 100, .kind = .knob } });
    try f.ev(.{ .pointer_down = .{ .x = kc[0], .y = kc[1] } });
    try f.ev(.{ .pointer_move = .{ .x = kc[0] + 30, .y = kc[1] } });
    try f.ev(.{ .pointer_up = .{ .x = kc[0] + 30, .y = kc[1] } });
    try f.click(.{ .panel_param = .{ .dev = dev, .param = 109, .kind = .toggle } }, .{});
    const xr = f.v.findNode(.{ .panel_xy = .{ .dev = dev, .x = 100, .y = 101 } }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = xr.x + xr.w * 0.75, .y = xr.y + xr.h * 0.25 } });
    try f.ev(.{ .pointer_up = .{ .x = xr.x + xr.w * 0.75, .y = xr.y + xr.h * 0.25 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    var g100: [4]T.Gesture = undefined;
    var n100: usize = 0;
    var toggled = false;
    var xy_x: ?f32 = null;
    var xy_y: ?f32 = null;
    var in_xy = false;
    for (r) |q| if (q == .plugin_param) {
        const pp = q.plugin_param;
        if (pp.param == 109) toggled = pp.value == 0; // fake value 0.5 reads as on
        if (pp.param == 100 and !in_xy) {
            if (n100 < 4) g100[n100] = pp.gesture;
            n100 += 1;
            if (pp.gesture == .end) in_xy = true;
        } else if (in_xy and pp.param == 100) xy_x = pp.value else if (in_xy and pp.param == 101) xy_y = pp.value;
    };
    try testing.expectEqualSlices(T.Gesture, &.{ .begin, .change, .end }, g100[0..3]);
    try testing.expect(toggled);
    try testing.expectApproxEqAbs(@as(f32, 0.75), xy_x.?, 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.75), xy_y.?, 0.02);

    // tree: panel ids with values; a bad edit keeps the panel and reports the line
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "device_panel" });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    var knob_found = false;
    for (parsed.value.object.get("nodes").?.array.items) |nd| {
        const id = nd.object.get("id").?.string;
        if (std.mem.endsWith(u8, id, ".panel.0.0")) {
            knob_found = true;
            try testing.expectEqualStrings("knob", nd.object.get("role").?.string);
            try testing.expectEqual(@as(i64, 100), nd.object.get("value").?.object.get("param").?.integer);
        }
    }
    try testing.expect(knob_found);
    try f.v.panels.set("com.example.filter", ".{ .plugin = 1 }");
    try testing.expect(f.v.panels.get("com.example.filter") != null);
    try testing.expect(f.v.panels.errorOf("com.example.filter").len > 0);
}

// ------------------------------------------------------------------ M3

fn countEdits(r: []const T.Request, comptime tag: std.meta.Tag(core.Command)) usize {
    var n: usize = 0;
    for (r) |q| if (q == .edit and q.edit.cmd == tag) {
        n += 1;
    };
    return n;
}
test "M3: Cmd-click a control adds its lane; points add/move/bend/delete; rows below shift; tree" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const t1 = f.p.tracks.items[1].id;
    const y1_before = f.v.trackRow(f.v.layout(), 1).y;
    try f.click(.{ .gain = t0 }, .{ .cmd = true });
    gpa.free(try f.frame(.{}));
    const tr0 = &f.p.tracks.items[0];
    try testing.expectEqual(@as(usize, 1), tr0.auto_lanes.items.len);
    try testing.expectEqual(core.project.params.track_gain, tr0.auto_lanes.items[0].addr.param);
    try testing.expectEqual(@as(f32, 0), tr0.gain_db); // Cmd-click did not move the fader
    const lane = tr0.auto_lanes.items[0].id;
    gpa.free(try f.frame(.{}));
    // track 0 is open: strip + one lane push track 1 down; hit-testing follows
    const L = f.v.layout();
    try testing.expectApproxEqAbs(y1_before + 66 + 40, f.v.trackRow(L, 1).y, 0.01);
    try testing.expect(f.v.findNode(.{ .mute = t1 }) != null);
    try testing.expectEqual(@as(?usize, 0), f.v.trackAtY(L, &f.p, f.v.trackRow(L, 0).y + 80));
    // click in the lane body adds a point at that value
    const body = f.v.findNode(.{ .auto_lane = lane }).?.rect;
    const px = f.v.tickToX(L, 4 * tpq);
    try f.ev(.{ .pointer_down = .{ .x = px, .y = body.y + body.h * 0.25 } });
    try f.ev(.{ .pointer_up = .{ .x = px, .y = body.y + body.h * 0.25 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 1), tr0.auto_points.items.len);
    const pt = tr0.auto_points.items[0];
    try testing.expectEqual(@as(core.Tick, 4 * tpq), pt.tick);
    try testing.expectApproxEqAbs(@as(f32, 0.75), pt.value, 0.02);
    gpa.free(try f.frame(.{})); // a new point is drawn from the next frame (its id comes from the model)
    // drag: one coalesce key per drag
    const pc = f.centre(.{ .auto_point = pt.id });
    try f.ev(.{ .pointer_down = .{ .x = pc[0], .y = pc[1] } });
    for (1..6) |k| try f.ev(.{ .pointer_move = .{ .x = pc[0] + @as(f32, @floatFromInt(k)) * f.v.ppq, .y = pc[1] + @as(f32, @floatFromInt(k)) } });
    try f.ev(.{ .pointer_up = .{ .x = pc[0] + 5 * f.v.ppq, .y = pc[1] + 5 } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(countEdits(r, .move_auto_point) >= 5);
    var key: u64 = 0;
    for (r) |q| if (q == .edit and q.edit.cmd == .move_auto_point) {
        if (key == 0) key = q.edit.coalesce;
        try testing.expectEqual(key, q.edit.coalesce);
    };
    try testing.expect(key != 0);
    try testing.expectEqual(@as(core.Tick, 9 * tpq), tr0.auto_points.items[0].tick);
    try testing.expect(tr0.auto_points.items[0].value < 0.75);
    // Alt-drag bends, double-click deletes
    const pc2 = f.centre(.{ .auto_point = pt.id });
    try f.ev(.{ .pointer_down = .{ .x = pc2[0], .y = pc2[1], .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_move = .{ .x = pc2[0], .y = pc2[1] - 30, .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_up = .{ .x = pc2[0], .y = pc2[1] - 30 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0.5), tr0.auto_points.items[0].bend, 0.01);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var b: [64]u8 = undefined;
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = try std.fmt.bufPrint(&b, "arrangement.track.{d}.auto", .{t0}) });
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    const nodes = parsed.value.object.get("nodes").?.array.items;
    try testing.expectEqual(@as(usize, 4), nodes.len); // lane, its on/remove buttons (UX audit F8), its point
    try testing.expectEqualStrings("Gain", nodes[0].object.get("name").?.string);
    try testing.expect(nodes[3].object.get("states").?.object.get("visible").?.bool);
    const pc3 = f.centre(.{ .auto_point = pt.id });
    try f.ev(.{ .pointer_down = .{ .x = pc3[0], .y = pc3[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = pc3[0], .y = pc3[1] } });
    try f.click(.{ .auto_lane_on = lane }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), tr0.auto_points.items.len);
    try testing.expect(!tr0.auto_lanes.items[0].on);
    // close: rows uniform again
    try f.click(.{ .auto_toggle = t0 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(y1_before, f.v.trackRow(f.v.layout(), 1).y, 0.01);
}

test "M3: modulator strip: add kinds, LFO editor, macro, source; drag handle onto a control routes; Alt-drag depth; rings" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const t1 = f.p.tracks.items[1].id;
    try f.click(.{ .auto_toggle = t0 }, .{});
    gpa.free(try f.frame(.{}));
    for ([_]core.project.ModulatorKind{ .lfo, .macro, .envelope_follower }) |kd| try f.click(.{ .add_mod = .{ .track = t0, .kind = kd } }, .{});
    gpa.free(try f.frame(.{}));
    const mods = f.p.tracks.items[0].modulators.items;
    try testing.expectEqual(@as(usize, 3), mods.len);
    const lfo = mods[0].id;
    const mac = mods[1].id;
    const env = mods[2].id;
    gpa.free(try f.frame(.{}));
    // LFO: the shaper editor edits the modulator's shape; the rate chip steps the rate
    try f.click(.{ .shape_area = lfo }, .{});
    try f.click(.{ .shape_chip_rate = lfo }, .{});
    const r1 = try f.frame(.{});
    gpa.free(r1);
    try testing.expectEqual(@as(u8, 3), f.p.tracks.items[0].modulators.items[0].shape.n);
    try testing.expect(f.p.tracks.items[0].modulators.items[0].shape.rate != (core.project.Shape{}).rate);
    // macro: a drag adjusts (D193: a press alone changes nothing), env source cycles to the other track
    const mr = f.v.findNode(.{ .mod_macro = mac }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = mr.x + mr.w * 0.1, .y = mr.y + 4 } });
    try f.ev(.{ .pointer_up = .{ .x = mr.x + mr.w * 0.9, .y = mr.y + 4 } });
    try f.click(.{ .mod_source = env }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0.8), f.p.tracks.items[0].modulators.items[1].value, 0.02);
    try testing.expectEqual(t1, f.p.tracks.items[0].modulators.items[2].source);
    // drag the LFO's handle onto track 1's pan → route (once)
    const h = f.centre(.{ .mod_handle = lfo });
    const pan = f.centre(.{ .pan = t1 });
    for (0..2) |_| {
        try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
        try f.ev(.{ .pointer_move = .{ .x = pan[0], .y = pan[1] } });
        try f.ev(.{ .pointer_up = .{ .x = pan[0], .y = pan[1] } });
        gpa.free(try f.frame(.{}));
    }
    const routes = f.p.tracks.items[0].routes.items;
    try testing.expectEqual(@as(usize, 1), routes.len);
    try testing.expectEqual(t1, routes[0].addr.owner);
    try testing.expectEqual(core.project.params.track_pan, routes[0].addr.param);
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[1].pan); // the drop did not move the knob
    // Alt-drag on the routed pan sets depth (up = more)
    try f.ev(.{ .pointer_down = .{ .x = pan[0], .y = pan[1], .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_move = .{ .x = pan[0], .y = pan[1] - 30, .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_up = .{ .x = pan[0], .y = pan[1] - 30 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0.5), f.p.tracks.items[0].routes.items[0].depth, 0.01);
    // rings: a live value draws more instances than without
    const pv = [_]T.ParamValue{.{ .addr = .{ .owner = t1, .param = core.project.params.track_pan }, .base = 0.5, .value = 0.8 }};
    gpa.free(try f.frame(.{}));
    const n0 = f.v.n_instances;
    gpa.free(try f.frame(.{ .param_values = &pv, .mod_values = &.{.{ .modulator = lfo, .value = 0.3 }} }));
    try testing.expect(f.v.n_instances > n0);
    // tree: modulators with route children; removing the modulator removes its routes
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var b: [64]u8 = undefined;
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = try std.fmt.bufPrint(&b, "arrangement.track.{d}.mod.{d}", .{ t0, lfo }) });
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"role\":\"route\"") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"live\":0.3000") != null);
    try f.click(.{ .mod_remove = lfo }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[0].routes.items.len);
}

test "M3: AUTO record toggle, param gestures, Save as panel, docked editor rect follows the panel" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.plugin_params = .{ .count = FakeParams.count, .get = FakeParams.get };
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    try f.click(.{ .auto_record = {} }, .{});
    const g = f.centre(.{ .gain = t0 });
    try f.ev(.{ .pointer_down = .{ .x = g[0], .y = g[1] } });
    try f.ev(.{ .pointer_move = .{ .x = g[0] + 20, .y = g[1] } });
    try f.ev(.{ .pointer_up = .{ .x = g[0] + 20, .y = g[1] } });
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        try testing.expect(findReq(r, .automation_record).?.automation_record.on);
        var gs: [3]T.Gesture = undefined;
        var n: usize = 0;
        for (r) |q| if (q == .param_gesture) {
            try testing.expectEqual(t0, q.param_gesture.addr.owner);
            if (n < 3) gs[n] = q.param_gesture.gesture;
            n += 1;
        };
        try testing.expectEqualSlices(T.Gesture, &.{ .begin, .change, .end }, gs[0..3]);
    }
    const dev = (try f.p.apply(gpa, .{ .add_plugin = .{ .track = t0, .format = .clap, .uid = Name.from("com.example.filter"), .name = Name.from("Filter") } })).created;
    try f.click(.{ .track_header = t0 }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .save_panel = dev }, .{});
    try f.click(.{ .plugin_editor = dev }, .{}); // in-process → dock
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        const sp = findReq(r, .save_panel).?.save_panel;
        try testing.expectEqualStrings("com.example.filter", sp.uid);
        const zon = try gpa.dupeZ(u8, sp.zon);
        defer gpa.free(zon);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const panel = try view.panels.parse(arena.allocator(), zon, null);
        var n: usize = 0;
        for (panel.sections) |s| n += s.widgets.len;
        try testing.expectEqual(@as(usize, 80), n);
    }
    gpa.free(try f.frame(.{})); // the docked area is laid out; its rect goes to the app
    const area = f.v.findNode(.{ .editor_area = dev }).?.rect;
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        try testing.expect(findReq(r, .dock_editor) == null); // unchanged: not resent
    }
    f.v.resize(1200, 800, 2);
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        const d = findReq(r, .dock_editor).?.dock_editor;
        try testing.expect(d.rect != null and d.rect.?.w != area.w);
        try testing.expectEqual(f.v.findNode(.{ .editor_area = dev }).?.rect.w, d.rect.?.w);
    }
    try f.click(.{ .plugin_editor = dev }, .{}); // toggle off → removed
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        try testing.expect(findReq(r, .dock_editor).?.dock_editor.rect == null);
    }
    try testing.expect(f.v.dock_sent == null);
}

// ------------------------------------------------------------------ M4: MIDI clips + piano roll

const piano = view.piano;

fn midiFixture(gpa: std.mem.Allocator) !struct { f: Fixture, track: core.Id, clip: core.Id, n1: core.Id, n2: core.Id } {
    var f = try Fixture.init(gpa, 2);
    errdefer f.deinit();
    const t = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi, .color = 0x9b7bff } })).created;
    const c = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = t, .start = 4 * tpq, .length = 4 * tpq, .name = Name.from("riff") } })).created;
    const n1 = (try f.p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = 0, .length = tpq, .key = 60 } })).created;
    const n2 = (try f.p.apply(gpa, .{ .add_note = .{ .clip = c, .tick = tpq, .length = tpq, .key = 64 } })).created;
    // another MIDI track whose notes show semi-transparent (not interactive)
    const t2 = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Bass"), .kind = .midi } })).created;
    const c2 = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = t2, .start = 4 * tpq, .length = 4 * tpq } })).created;
    _ = try f.p.apply(gpa, .{ .add_note = .{ .clip = c2, .tick = 0, .length = 2 * tpq, .key = 48 } });
    return .{ .f = f, .track = t, .clip = c, .n1 = n1, .n2 = n2 };
}

fn edits(reqs: []const T.Request, comptime tag: std.meta.Tag(core.Command)) usize {
    var n: usize = 0;
    for (reqs) |r| if (r == .edit and r.edit.cmd == tag) {
        n += 1;
    };
    return n;
}

test "M4: MIDI clips in the arrangement; double-click opens the piano roll; tree ids" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    gpa.free(try f.frame(.{}));
    const c = f.centre(.{ .midi_clip = m.clip });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    try testing.expectEqual(@as(?core.Id, m.clip), f.v.pr.clip);
    gpa.free(try f.frame(.{})); // drawn with the taller bottom area
    try testing.expect(f.v.findNode(.{ .piano_note = m.n1 }) != null);
    try testing.expect(f.v.findNode(.piano_grid) != null);
    // only this clip's notes are interactive (other tracks' notes are drawn, not hit-tested)
    var notes: usize = 0;
    for (f.v.nodes.items) |n| notes += @intFromBool(n.target == .piano_note);
    try testing.expectEqual(@as(usize, 2), notes);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    var ids = std.StringHashMap(std.json.Value).init(gpa);
    defer ids.deinit();
    for (parsed.value.object.get("nodes").?.array.items) |n| try ids.put(n.object.get("id").?.string, n);
    var b: [96]u8 = undefined;
    try testing.expect(ids.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.midi_clip.{d}", .{ m.track, m.clip })) != null);
    const pr = ids.get("piano_roll").?;
    try testing.expectEqual(@as(i64, @intCast(m.clip)), pr.object.get("value").?.object.get("clip").?.integer);
    const note = ids.get(try std.fmt.bufPrint(&b, "piano_roll.note.{d}", .{m.n2})).?;
    try testing.expectEqual(@as(i64, 64), note.object.get("value").?.object.get("key").?.integer);
    for ([_][]const u8{ "piano_roll.grid", "piano_roll.velocity", "piano_roll.tool.draw", "piano_roll.scale_mode", "piano_roll.chord", "area.editor.devices", "area.editor.piano", "arrangement.add_midi_track" }) |id| {
        if (ids.get(id) == null) std.debug.print("missing {s}\n", .{id});
        try testing.expect(ids.get(id) != null);
    }
    // switch the area back to the device panel
    try f.click(.{ .area_editor = .devices }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Bottom.devices, f.v.bottom);
}

test "M4 piano roll: draw a note, a scale chord in one command; move, resize, velocity, box select, delete" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    const P = piano.parts(L);
    // draw at key 67, beat 2 (+ a bit): snapped down to the 1/16 grid
    const x = piano.tickX(&f.v, P, 2 * tpq) + 3;
    const y = piano.keyY(&f.v, P, 67) + 4;
    try f.ev(.{ .pointer_down = .{ .x = x, .y = y } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
    var r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .add_notes)); // M5: batch command
    for (r) |q| if (q == .edit and q.edit.cmd == .add_notes) {
        try testing.expectEqual(@as(usize, 1), q.edit.cmd.add_notes.notes.len);
        try testing.expectEqual(@as(u8, 67), q.edit.cmd.add_notes.notes[0].key);
        try testing.expectEqual(2 * tpq, q.edit.cmd.add_notes.notes[0].tick);
    };
    // M5: drawing auditions the note through the track's instrument, released on pointer up
    var aud: usize = 0;
    for (r) |q| if (q == .audition) {
        try testing.expectEqual(m.track, q.audition.track);
        try testing.expectEqual(@as(u8, 67), q.audition.key);
        try testing.expectEqual(aud == 0, q.audition.on);
        aud += 1;
    };
    try testing.expectEqual(@as(usize, 2), aud);
    gpa.free(r);
    // C major + scale triad stamp: G → G B D, locked to the scale (G# → G), one coalesce key
    f.v.pr.mode = .major;
    f.v.pr.chord = .scale_triad;
    const y2 = piano.keyY(&f.v, P, 68) + 4; // G#: not in C major
    try f.ev(.{ .pointer_down = .{ .x = x + 40, .y = y2 } });
    try f.ev(.{ .pointer_up = .{ .x = x + 40, .y = y2 } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .add_notes));
    var keys: [3]u8 = undefined;
    for (r) |q| if (q == .edit and q.edit.cmd == .add_notes) {
        try testing.expectEqual(@as(usize, 3), q.edit.cmd.add_notes.notes.len);
        for (q.edit.cmd.add_notes.notes, &keys) |n, *kk| kk.* = n.key;
        try testing.expect(q.edit.coalesce != 0);
    };
    try testing.expectEqualSlices(u8, &.{ 67, 71, 74 }, &keys);
    gpa.free(r);
    f.v.pr.chord = .off;
    f.v.pr.mode = .off;
    gpa.free(try f.frame(.{}));

    // select n1 + shift n2, drag n1 up 2 keys and right one beat: both move
    try f.click(.{ .piano_note = m.n1 }, .{});
    try f.click(.{ .piano_note = m.n2 }, .{ .shift = true });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.v.pr.sel.count());
    const c = f.centre(.{ .piano_note = m.n1 });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0] + f.v.pr.ppq, .y = c[1] - 2 * f.v.pr.key_h } });
    try f.ev(.{ .pointer_up = .{ .x = c[0] + f.v.pr.ppq, .y = c[1] - 2 * f.v.pr.key_h } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .edit_notes)); // M5: one op for the whole selection
    gpa.free(r);
    const nt = &f.p.tracks.items[2].notes.items;
    try testing.expectEqual(@as(u8, 62), nt.*[0].key);
    try testing.expectEqual(tpq, nt.*[0].tick);
    try testing.expectEqual(@as(u8, 66), nt.*[1].key);
    try testing.expectEqual(2 * tpq, nt.*[1].tick);

    // resize both by half a beat from n2's end
    gpa.free(try f.frame(.{}));
    const e = f.centre(.{ .piano_note_r = m.n2 });
    try f.ev(.{ .pointer_down = .{ .x = e[0], .y = e[1] } });
    try f.ev(.{ .pointer_move = .{ .x = e[0] + f.v.pr.ppq / 2, .y = e[1] } });
    try f.ev(.{ .pointer_up = .{ .x = e[0] + f.v.pr.ppq / 2, .y = e[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(tpq + @divTrunc(tpq, 2), nt.*[0].length);
    try testing.expectEqual(tpq + @divTrunc(tpq, 2), nt.*[1].length);

    // velocity lane: drag the stem to the bottom
    gpa.free(try f.frame(.{}));
    const vs = f.centre(.{ .piano_vel = m.n1 });
    try f.ev(.{ .pointer_down = .{ .x = vs[0], .y = vs[1] } });
    try f.ev(.{ .pointer_move = .{ .x = vs[0], .y = P.vel.y + P.vel.h } });
    try f.ev(.{ .pointer_up = .{ .x = vs[0], .y = P.vel.y + P.vel.h } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 127.0), nt.*[0].velocity, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 127.0), nt.*[1].velocity, 1e-6);

    // box select (Select tool) everything, then Delete removes them in one step
    f.v.pr.tool = .select;
    try f.ev(.{ .key = .{ .key = .escape } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), f.v.pr.sel.count());
    try f.ev(.{ .pointer_down = .{ .x = P.grid.x + 1, .y = P.grid.y + 1 } });
    try f.ev(.{ .pointer_move = .{ .x = P.grid.x + P.grid.w - 1, .y = P.grid.y + P.grid.h - 1 } });
    try f.ev(.{ .pointer_up = .{ .x = P.grid.x + P.grid.w - 1, .y = P.grid.y + P.grid.h - 1 } });
    gpa.free(try f.frame(.{}));
    const visible = f.v.pr.sel.count();
    try testing.expect(visible >= 2);
    try f.ev(.{ .key = .{ .key = .delete } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .remove_notes));
    gpa.free(r);
    try testing.expectEqual(@as(usize, 6) - visible, f.p.tracks.items[2].notes.items.len);
}

test "piano roll (Draw): a double-click on an empty spot places one note, not two stacked" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    f.v.pr.tool = .draw;
    const P = piano.parts(f.v.layout());
    const x = piano.tickX(&f.v, P, 2 * tpq) + 3;
    const y = piano.keyY(&f.v, P, 67) + 4;
    // both presses arrive before the next frame draws the first note (a quick double-click)
    try f.ev(.{ .pointer_down = .{ .x = x, .y = y, .clicks = 1 } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
    try f.ev(.{ .pointer_down = .{ .x = x, .y = y, .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    var placed: usize = 0;
    for (r) |q| if (q == .edit and q.edit.cmd == .add_notes) {
        placed += q.edit.cmd.add_notes.notes.len;
    };
    try testing.expectEqual(@as(usize, 1), placed);
}

test "M5 piano roll: Cmd+A/C/V/D/U, Alt+J — select all, copy, paste at the playhead, duplicate, quantise, legato; audition on a key" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    f.v.pr.key_h = 10; // this test is not about zoom (D93 made 16 pt the default)
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const notes = &f.p.tracks.items[2].notes;
    const cmd: T.Mods = .{ .cmd = true };
    // Cmd+A selects both notes of the clip
    try f.ev(.{ .key = .{ .key = .a, .mods = cmd } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.v.pr.sel.count());
    // Cmd+D: copy + one add_notes right after the selection (2 beats later); the copies get selected
    try f.ev(.{ .key = .{ .key = .d, .mods = cmd } });
    var r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .add_notes));
    gpa.free(r);
    try testing.expectEqual(@as(usize, 4), notes.items.len);
    try testing.expectEqual(2 * tpq, notes.items[2].tick);
    try testing.expectEqual(3 * tpq, notes.items[3].tick);
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.v.pr.sel.count());
    try testing.expect(f.v.pr.sel.contains(notes.items[2].id) and f.v.pr.sel.contains(notes.items[3].id));
    // Cmd+V with the playhead inside the clip (song beat 7.5 = content beat 3.5): pasted there
    try f.ev(.{ .key = .{ .key = .v, .mods = cmd } });
    r = try f.frame(.{ .playhead = 7 * tpq + @divTrunc(tpq, 2) });
    gpa.free(r);
    try testing.expectEqual(@as(usize, 6), notes.items.len);
    try testing.expectEqual(3 * tpq + @divTrunc(tpq, 2), notes.items[4].tick);
    // Cmd+U: quantise the selection (the pasted notes) to the 1/16 grid — already on it: no move
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.v.pr.sel.count());
    try f.ev(.{ .key = .{ .key = .u, .mods = cmd } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .quantize_notes));
    gpa.free(r);
    try testing.expectEqual(3 * tpq + @divTrunc(tpq, 2), notes.items[4].tick);
    // ⌥J with nothing selected: legato over the whole clip, one command (D93: ⌘J = join, as Live)
    try f.ev(.{ .key = .{ .key = .escape } });
    try f.ev(.{ .key = .{ .key = .j, .mods = .{ .alt = true } } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .legato_notes));
    gpa.free(r);
    try testing.expectEqual(tpq, notes.items[0].length); // n1 (beat 0) lasts until n2 (beat 1)
    // clicking a key auditions it on the clip's track until release
    const L = f.v.layout();
    const P = piano.parts(L);
    const ky = piano.keyY(&f.v, P, 72) + 3;
    try f.ev(.{ .pointer_down = .{ .x = P.keys.x + 5, .y = ky } });
    r = try f.frame(.{});
    var on = false;
    for (r) |q| if (q == .audition) {
        on = q.audition.on and q.audition.key == 72 and q.audition.track == m.track;
    };
    gpa.free(r);
    try testing.expect(on);
    try f.ev(.{ .pointer_up = .{ .x = P.keys.x + 5, .y = ky } });
    r = try f.frame(.{});
    var off = false;
    for (r) |q| if (q == .audition) {
        off = !q.audition.on and q.audition.key == 72;
    };
    gpa.free(r);
    try testing.expect(off);
}

test "M4 arrangement: drag a MIDI clip to another track; left trim keeps notes; Delete removes it; + MIDI adds a MIDI track" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    // trim the left edge one beat right: offset follows
    const l = f.centre(.{ .midi_clip_l = m.clip });
    try f.ev(.{ .pointer_down = .{ .x = l[0], .y = l[1] } });
    try f.ev(.{ .pointer_move = .{ .x = l[0] + f.v.ppq, .y = l[1] } });
    try f.ev(.{ .pointer_up = .{ .x = l[0] + f.v.ppq, .y = l[1] } });
    gpa.free(try f.frame(.{}));
    const mc = f.p.tracks.items[2].midi_clips.items[0];
    try testing.expectEqual(5 * tpq, mc.start);
    try testing.expectEqual(tpq, mc.offset);
    try testing.expectEqual(3 * tpq, mc.length);
    // move to track 3 (the other MIDI track), notes travel along
    const c = f.centre(.{ .midi_clip = m.clip });
    const row3 = f.v.trackRow(L, 3);
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0], .y = row3.y + row3.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = c[0], .y = row3.y + row3.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[2].midi_clips.items.len);
    try testing.expectEqual(@as(usize, 3), f.p.tracks.items[3].notes.items.len);
    // Delete removes the selected MIDI clip
    try f.ev(.{ .key = .{ .key = .delete } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[3].midi_clips.items.len);
    // + MIDI
    try f.click(.add_midi_track, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.TrackKind.midi, f.p.tracks.items[4].kind);
    // D203: double-click & drag on an empty MIDI lane creates a clip of the dragged length and opens the piano roll
    gpa.free(try f.frame(.{}));
    const row4 = f.v.trackRow(L, 4);
    const x0 = f.v.tickToX(L, 8 * tpq);
    const x1 = f.v.tickToX(L, 16 * tpq); // 2 bars
    try f.ev(.{ .pointer_down = .{ .x = x0, .y = row4.y + row4.h / 2, .clicks = 2 } });
    try f.ev(.{ .pointer_move = .{ .x = x1, .y = row4.y + row4.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = x1, .y = row4.y + row4.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[4].midi_clips.items.len);
    try testing.expectEqual(@as(core.Tick, 8 * tpq), f.p.tracks.items[4].midi_clips.items[0].start);
    try testing.expectEqual(@as(core.Tick, 8 * tpq), f.p.tracks.items[4].midi_clips.items[0].length);
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Bottom.piano, f.v.bottom);
    try testing.expectEqual(@as(?core.Id, f.p.tracks.items[4].midi_clips.items[0].id), f.v.pr.clip);
}

test "D109: in 3die the Warp glass switch acts on release; a click flips it, a drag ends at the nearer end; held it is glass" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.tok.look.skin = .die;
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id;
    try f.click(.{ .clip = clip }, .{});
    gpa.free(try f.frame(.{}));
    const sw: view.Target = .{ .clip_warp = clip };
    const r = f.v.findNode(sw).?.rect;
    const y = r.y + r.h / 2;
    // press alone changes nothing; the knob is glass while held
    try f.ev(.{ .pointer_down = .{ .x = r.x + 6, .y = y } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.p.tracks.items[0].clips.items[1].warp.on);
    try testing.expect(f.v.drag == .gswitch);
    const held = f.v.gsw.get("clip_bar.warp", false);
    try testing.expect(held.glass.x > 0.99 and held.pos.x < 0.01);
    try f.ev(.{ .pointer_up = .{ .x = r.x + 6, .y = y } }); // a click: on
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].clips.items[1].warp.on);
    // a short drag back (less than half the travel): stays on
    try drag(&f, .{ r.x + r.w - 6, y }, .{ r.x + r.w - 10, y }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].clips.items[1].warp.on);
    // dragged to the other end and held: the knob follows, nothing committed yet
    try f.ev(.{ .pointer_down = .{ .x = r.x + r.w - 6, .y = y } });
    try f.ev(.{ .pointer_move = .{ .x = r.x + r.w - 13, .y = y } }); // 7 of ~12.6 pt travel
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.drag.gswitch.pos > 0.2 and f.v.drag.gswitch.pos < 0.8);
    try testing.expect(f.p.tracks.items[0].clips.items[1].warp.on);
    try f.ev(.{ .pointer_move = .{ .x = r.x, .y = y } });
    try f.ev(.{ .pointer_up = .{ .x = r.x, .y = y } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.p.tracks.items[0].clips.items[1].warp.on);
}

test "M4 stretch: clip warp bar toggles warp, cycles the mode, transposes; markers drawn; warped left trim follows markers" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id;
    try f.click(.{ .clip = clip }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .clip_warp = clip }) != null);
    try f.click(.{ .clip_warp = clip }, .{});
    gpa.free(try f.frame(.{}));
    var c = f.p.tracks.items[0].clips.items[1];
    try testing.expect(c.warp.on);
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].warp_markers.items.len);
    try f.click(.{ .clip_warp_mode = clip }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .clip_transpose = .{ .clip = clip, .delta = 1 } }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .clip_transpose = .{ .clip = clip, .delta = 1 } }, .{});
    gpa.free(try f.frame(.{}));
    c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(core.project.WarpMode.complex_pro, c.warp.mode);
    try testing.expectEqual(@as(i8, 2), c.warp.transpose);

    // bend the warp: the source's first 60 s now span 240 beats (half speed at 120 bpm), so a
    // left trim by 2 beats moves the offset by 0.5 s, not 1 s
    const ms = f.p.tracks.items[0].warp_markers.items;
    _ = try f.p.apply(gpa, .{ .move_warp_marker = .{ .marker = ms[1].id, .frame = ms[1].frame, .tick = 240 * tpq } });
    gpa.free(try f.frame(.{}));
    const h = f.centre(.{ .clip_l = clip });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = h[0] + 20, .y = h[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h[0] + 40, .y = h[1] } }); // +2 quarters (20 px per quarter)
    gpa.free(try f.frame(.{}));
    c = f.p.tracks.items[0].clips.items[1];
    try testing.expectEqual(10 * tpq, c.start);
    try testing.expectEqual(@as(u64, 48_000 + 24_000), c.offset);
}

test "M4 mixer: fold a group, send bars per return, + Track above returns, + Return, Cmd+G" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4); // T0 = group, T1/T2 inside, T3 = return
    defer f.deinit();
    const ids = [_]core.Id{ f.p.tracks.items[0].id, f.p.tracks.items[1].id, f.p.tracks.items[2].id, f.p.tracks.items[3].id };
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = ids[0], .role = .group } });
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = ids[3], .role = .ret } });
    for (ids[1..3]) |c| _ = try f.p.apply(gpa, .{ .set_track_parent = .{ .track = c, .parent = ids[0] } });
    f.v.tok.track_h = 56; // design/tokens.json (the send row needs ≥ 54 px)
    gpa.free(try f.frame(.{}));
    // every non-return track has one send bar for the return; the return has none
    try testing.expect(f.v.findNode(.{ .send = .{ .track = ids[1], .ret = ids[3] } }) != null);
    try testing.expect(f.v.findNode(.{ .send = .{ .track = ids[0], .ret = ids[3] } }) != null);
    try testing.expect(f.v.findNode(.{ .send = .{ .track = ids[3], .ret = ids[3] } }) == null);
    // drag the send: set_send edits with one coalesce key, double-click removes it
    const s = f.centre(.{ .send = .{ .track = ids[1], .ret = ids[3] } });
    try f.ev(.{ .pointer_down = .{ .x = s[0], .y = s[1] } });
    for (1..5) |k| try f.ev(.{ .pointer_move = .{ .x = s[0] + @as(f32, @floatFromInt(k)) * 6, .y = s[1] } });
    try f.ev(.{ .pointer_up = .{ .x = s[0] + 24, .y = s[1] } });
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        var key: ?u64 = null;
        for (r) |q| if (q == .edit and q.edit.cmd == .set_send) {
            if (key) |k| try testing.expectEqual(k, q.edit.coalesce) else key = q.edit.coalesce;
        };
        try testing.expect(key != null);
    }
    try testing.expectEqual(ids[3], f.p.tracks.items[1].sends[0].target);
    try testing.expect(f.p.tracks.items[1].sends[0].gain_db > -60);
    const s2 = f.centre(.{ .send = .{ .track = ids[1], .ret = ids[3] } });
    try f.ev(.{ .pointer_down = .{ .x = s2[0], .y = s2[1], .clicks = 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.none, f.p.tracks.items[1].sends[0].target);
    // fold: the children take no height and are not drawn; the return moves up
    const ret_y0 = f.centre(.{ .track_header = ids[3] })[1];
    try f.click(.{ .fold = ids[0] }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .track_header = ids[1] }) == null);
    try testing.expect(f.centre(.{ .track_header = ids[3] })[1] < ret_y0 - 2 * f.v.tok.track_h + 1);
    try f.click(.{ .fold = ids[0] }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .track_header = ids[1] }) != null);
    // + Track goes above the return; + Return asks the app; Cmd+G on a selected track asks too
    try f.click(.add_track, .{});
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
    }
    try testing.expectEqual(core.project.TrackRole.ret, f.p.tracks.items[f.p.tracks.items.len - 1].role);
    try f.click(.add_return, .{});
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        try testing.expect(findReq(r, .add_return) != null);
    }
    try f.click(.{ .track_header = ids[2] }, .{});
    try f.ev(.{ .key = .{ .key = .g, .mods = .{ .cmd = true } } });
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        try testing.expectEqual(ids[2], findReq(r, .group_track).?.group_track.track);
    }
    // Shift+Cmd+G: out of the group
    try f.ev(.{ .key = .{ .key = .g, .mods = .{ .cmd = true, .shift = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.none, f.p.tracks.items[2].parent);
}

// ---- M5 FX
test "M5 pitch: tune device in the FX panel: six param rows, live readout row, scale choice cycles" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const d = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .tune } })).created;
    f.v.sel_track = tr;
    f.v.sel_device = d;
    // readout through the FX meter slots: detected Hz, corrected Hz, target note
    gpa.free(try f.frame(.{ .fx_gr = &.{.{ .dev = d, .gr = .{ 223.85, 220, 57 } }} }));
    for (0..core.fx.visibleCount(.tune)) |i| try testing.expect(f.v.findNode(.{ .fx_param = .{ .dev = d, .param = @intCast(i) } }) != null);
    var idb: [64]u8 = undefined;
    for ([_][]const u8{ "detected", "corrected", "pitch_meter" }) |w|
        try testing.expect(f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.{s}", .{ d, w }), null) != null);
    try f.click(.{ .fx_param = .{ .dev = d, .param = core.fx.tune.scale } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].devices.items[0].fx[core.fx.tune.scale] != 0);
}

test "M5 FX panel: param rows from the spec table; drag is one coalesced edit; choice cycles; key chip; GR meter" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const kick = f.p.tracks.items[1].id;
    const c = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .compressor } })).created;
    f.v.sel_track = tr;
    f.v.sel_device = c;
    gpa.free(try f.frame(.{ .fx_gr = &.{.{ .dev = c, .gr = .{ -6.5, 0, 0 } }} }));
    // every compressor param has a row; the meter reports the app's value
    for (0..core.fx.specs(.compressor).len) |i| try testing.expect(f.v.findNode(.{ .fx_param = .{ .dev = c, .param = @intCast(i) } }) != null);
    var idb: [64]u8 = undefined;
    const gr = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.gr.0", .{c}), null);
    try testing.expect(gr != null);
    // drag the threshold bar: several set_fx_param edits sharing one coalesce key
    const th = f.v.findNode(.{ .fx_param = .{ .dev = c, .param = core.fx.comp.threshold } }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = th.x + th.w * 0.5, .y = th.y + th.h / 2 } });
    try f.ev(.{ .pointer_move = .{ .x = th.x + th.w * 0.25, .y = th.y + th.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = th.x + th.w * 0.25, .y = th.y + th.h / 2 } });
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        var key: ?u64 = null;
        var n: usize = 0;
        for (r) |q| if (q == .edit and q.edit.cmd == .set_fx_param) {
            if (key) |k| try testing.expectEqual(k, q.edit.coalesce) else key = q.edit.coalesce;
            n += 1;
        };
        try testing.expect(n >= 1 and key.? != 0);
    }
    // relative (UX audit F13): -18 dB is u 0.7; a quarter of the bar to the left gives u 0.45
    try testing.expectApproxEqAbs(@as(f32, -33), f.p.tracks.items[0].devices.items[0].fx[core.fx.comp.threshold], 0.5);
    // detector is a choice: a click cycles Peak → RMS
    try f.click(.{ .fx_param = .{ .dev = c, .param = core.fx.comp.detector } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 1), f.p.tracks.items[0].devices.items[0].fx[core.fx.comp.detector]);
    // the key chip cycles the sidechain to the other track
    try f.click(.{ .fx_key = c }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(kick, f.p.tracks.items[0].devices.items[0].sidechain);
    // double-click resets to the default
    const ctr = f.centre(.{ .fx_param = .{ .dev = c, .param = core.fx.comp.threshold } });
    try f.ev(.{ .pointer_down = .{ .x = ctr[0], .y = ctr[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = ctr[0], .y = ctr[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, -18), f.p.tracks.items[0].devices.items[0].fx[core.fx.comp.threshold]);
}

// ------------------------------------------------------------------ M5 layout: zoom, dividers, rack

const zoom = view.zoom;
const devices_ui = @import("devices_ui.zig");

fn drag(f: *Fixture, from: [2]f32, to: [2]f32, mods: T.Mods) !void {
    try f.ev(.{ .pointer_down = .{ .x = from[0], .y = from[1], .mods = mods } });
    try f.ev(.{ .pointer_move = .{ .x = (from[0] + to[0]) / 2, .y = (from[1] + to[1]) / 2, .mods = mods } });
    try f.ev(.{ .pointer_move = .{ .x = to[0], .y = to[1], .mods = mods } });
    try f.ev(.{ .pointer_up = .{ .x = to[0], .y = to[1], .mods = mods } });
}

fn hasTransport(r: []const T.Request) bool {
    for (r) |q| if (q == .transport) return true;
    return false;
}

test "M5 zoom: ruler drag zooms around the pressed time, sideways drag scrolls, a click still locates" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    const x0 = L.lanes.x + 300;
    const y0 = L.ruler.y + 12;
    const q0 = zoom.quarterAt(&f.v, L, x0);
    // down = zoom in; the pressed quarter stays under the pointer
    try f.ev(.{ .pointer_down = .{ .x = x0, .y = y0 } });
    try f.ev(.{ .pointer_move = .{ .x = x0, .y = y0 + 80 } });
    var r = try f.frame(.{});
    try testing.expect(!hasTransport(r)); // no locate while zooming
    gpa.free(r);
    try testing.expectApproxEqAbs(@as(f32, 20 * @exp(@as(f32, 0.8))), f.v.ppq, 0.01);
    try testing.expectApproxEqAbs(q0, zoom.quarterAt(&f.v, L, x0), 1e-3);
    // sideways: the same quarter follows the pointer (scroll)
    try f.ev(.{ .pointer_move = .{ .x = x0 - 120, .y = y0 + 80 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(q0, zoom.quarterAt(&f.v, L, x0 - 120), 1e-3);
    // up = zoom out past the start; released: no locate
    try f.ev(.{ .pointer_move = .{ .x = x0, .y = y0 - 60 } });
    try f.ev(.{ .pointer_up = .{ .x = x0, .y = y0 - 60 } });
    r = try f.frame(.{});
    try testing.expect(!hasTransport(r));
    gpa.free(r);
    try testing.expect(f.v.ppq < 20);
    try testing.expect(f.v.scroll_x >= 0);
    // clamped both ways
    try f.ev(.{ .pointer_down = .{ .x = x0, .y = y0 } });
    try f.ev(.{ .pointer_move = .{ .x = x0, .y = y0 + 5000 } });
    try f.ev(.{ .pointer_up = .{ .x = x0, .y = y0 + 5000 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(zoom.ppq_max, f.v.ppq);
    // grid adapts: 1/64 note snapping when zoomed far in
    try testing.expectEqual(@divTrunc(tpq, 16), zoom.gridTicks(f.v.ppq, 4));
    try testing.expectEqual(@as(core.Tick, tpq), zoom.gridTicks(20, 4));
    try testing.expectEqual(4 * 4 * tpq, zoom.gridTicks(1, 4));
}

test "M5 zoom: + / - around the playhead, Z to the selected clip, double-click fits the song, pinch, Cmd+Z stays undo" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    const st: T.Status = .{ .playhead = 8 * tpq };
    gpa.free(try f.frame(st));
    const L = f.v.layout();
    const ph_x = f.v.tickToX(L, 8 * tpq);
    try f.ev(.{ .key = .{ .key = .equal } });
    gpa.free(try f.frame(st));
    try testing.expectApproxEqAbs(@as(f32, 30), f.v.ppq, 0.01);
    try testing.expectApproxEqAbs(ph_x, f.v.tickToX(L, 8 * tpq), 0.01); // the playhead stays put
    try f.ev(.{ .key = .{ .key = .minus } });
    try f.ev(.{ .key = .{ .key = .minus } });
    gpa.free(try f.frame(st));
    try testing.expectApproxEqAbs(@as(f32, 20) / 1.5, f.v.ppq, 0.01);
    // Z: the selected clip fills the lanes (small margin)
    const clip_b = f.p.tracks.items[0].clips.items[1];
    try f.click(.{ .clip = clip_b.id }, .{});
    try f.ev(.{ .key = .{ .key = .z } });
    gpa.free(try f.frame(st));
    const x0 = f.v.tickToX(L, clip_b.start);
    const x1 = f.v.tickToX(L, clip_b.start + clip_b.length);
    try testing.expect(x0 >= L.lanes.x and x0 < L.lanes.x + 30);
    try testing.expect(x1 <= L.lanes.x + L.lanes.w and x1 > L.lanes.x + L.lanes.w - 30);
    // Cmd+Z is still undo, not a zoom
    const ppq_z = f.v.ppq;
    try f.ev(.{ .key = .{ .key = .z, .mods = .{ .cmd = true } } });
    const r = try f.frame(st);
    defer gpa.free(r);
    try testing.expect(r.len == 1 and r[0] == .undo);
    try testing.expectEqual(ppq_z, f.v.ppq);
    // double-click the ruler: the whole song (8 bars minimum) fits
    const rc = f.centre(.ruler);
    try f.ev(.{ .pointer_down = .{ .x = rc[0], .y = rc[1] } });
    try f.ev(.{ .pointer_up = .{ .x = rc[0], .y = rc[1] } });
    try f.ev(.{ .pointer_down = .{ .x = rc[0], .y = rc[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = rc[0], .y = rc[1] } });
    gpa.free(try f.frame(st));
    try testing.expectEqual(@as(f32, 0), f.v.scroll_x);
    const end_x = f.v.tickToX(L, zoom.songEnd(&f.p));
    try testing.expect(end_x <= L.lanes.x + L.lanes.w and end_x > L.lanes.x + L.lanes.w - 30);
    // pinch around the pointer
    const px = L.lanes.x + 400;
    const pq = zoom.quarterAt(&f.v, L, px);
    const before = f.v.ppq;
    try f.ev(.{ .magnify = .{ .x = px, .y = L.lanes.y + 10, .amount = 0.25 } });
    gpa.free(try f.frame(st));
    try testing.expectApproxEqAbs(before * 1.25, f.v.ppq, 0.001);
    try testing.expectApproxEqAbs(pq, zoom.quarterAt(&f.v, L, px), 1e-3);
}

test "M5 layout: bottom divider resizes, collapses below the threshold, click/Shift+Tab restore, double-click resets" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    _ = try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .eq } });
    f.v.sel_track = tr;
    gpa.free(try f.frame(.{}));
    const L0 = f.v.layout();
    const def = L0.panel.h;
    // hover: resize cursor; the divider sits on the hairline above the panel
    const c = f.centre(.{ .divider = .bottom });
    try testing.expectApproxEqAbs(L0.panel.y - 0.5, c[1], 0.01);
    try f.ev(.{ .pointer_move = .{ .x = 600, .y = c[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.Cursor.resize_ns, f.v.cursor());
    // drag up 100: the bottom area grows, the arrangement shrinks by as much
    try drag(&f, .{ 600, c[1] }, .{ 600, c[1] - 100 }, .{});
    gpa.free(try f.frame(.{}));
    var L = f.v.layout();
    try testing.expectApproxEqAbs(def + 100, L.panel.h, 0.01);
    try testing.expectApproxEqAbs(L0.arr.h - 100, L.arr.h, 0.01);
    try testing.expect(f.v.findNode(.{ .eq_curve = f.p.tracks.items[0].devices.items[0].id }).?.rect.h > 100); // reflowed
    // drag down below the threshold: collapsed to the header strip, body gone
    const c2 = f.centre(.{ .divider = .bottom });
    try drag(&f, .{ 600, c2[1] }, .{ 600, 900 - 30 }, .{});
    gpa.free(try f.frame(.{}));
    L = f.v.layout();
    try testing.expect(f.v.bottom_collapsed);
    try testing.expectEqual(view.Layout.panel_title_h, L.panel.h);
    try testing.expect(f.v.findNode(.{ .eq_curve = f.p.tracks.items[0].devices.items[0].id }) == null);
    try testing.expect(f.v.findNode(.{ .device_tab = f.p.tracks.items[0].devices.items[0].id }) != null); // strip keeps the header
    // a click on the strip's divider restores the last size
    try f.click(.{ .divider = .bottom }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.bottom_collapsed);
    try testing.expectApproxEqAbs(def + 100, f.v.layout().panel.h, 0.01);
    // Shift+Tab toggles
    try f.ev(.{ .key = .{ .key = .tab, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Layout.panel_title_h, f.v.layout().panel.h);
    try f.ev(.{ .key = .{ .key = .tab, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(def + 100, f.v.layout().panel.h, 0.01);
    // dragging up from the collapsed strip opens it at the dragged height
    try f.ev(.{ .key = .{ .key = .tab, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    const c3 = f.centre(.{ .divider = .bottom });
    try drag(&f, .{ 600, c3[1] }, .{ 600, c3[1] - 300 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(view.Layout.panel_title_h + 300, f.v.layout().panel.h, 0.01);
    // any height up to the ruler
    const c4 = f.centre(.{ .divider = .bottom });
    try drag(&f, .{ 600, c4[1] }, .{ 600, 0 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0), f.v.layout().arr.h);
    // double-click: default
    const c5 = f.centre(.{ .divider = .bottom });
    try f.ev(.{ .pointer_down = .{ .x = 600, .y = c5[1] } });
    try f.ev(.{ .pointer_up = .{ .x = 600, .y = c5[1] } });
    try f.ev(.{ .pointer_down = .{ .x = 600, .y = c5[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = 600, .y = c5[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(def, f.v.layout().panel.h, 0.01);
    // sizes are per editor: the piano roll keeps its own default
    f.v.bottom = .piano;
    try testing.expectApproxEqAbs(@round(@as(f32, 900) * 0.45), f.v.layout().panel.h, 0.01);
}

test "M5 layout: header column width and track heights (edge drag, double-click, Option+wheel)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    const t1 = f.p.tracks.items[1].id;
    // header column
    const hc = f.centre(.{ .divider = .headers });
    try f.ev(.{ .pointer_move = .{ .x = hc[0], .y = hc[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.Cursor.resize_ew, f.v.cursor());
    try drag(&f, hc, .{ hc[0] + 60, hc[1] }, .{});
    gpa.free(try f.frame(.{}));
    var L = f.v.layout();
    try testing.expectEqual(@as(f32, 280), L.headers.w);
    try testing.expectEqual(@as(f32, 280), L.lanes.x);
    try testing.expectEqual(@as(f32, 280), L.ruler.x);
    try testing.expectApproxEqAbs(@as(f32, 280 - 84), f.v.findNode(.{ .mute = t0 }).?.rect.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 279), f.v.findNode(.{ .track_header = t0 }).?.rect.w, 0.01);
    try testing.expectApproxEqAbs(L.lanes.x, f.v.tickToX(L, 0), 0.01);
    try f.ev(.{ .pointer_down = .{ .x = hc[0] + 60, .y = hc[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = hc[0] + 60, .y = hc[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Layout.header_w_default, f.v.layout().headers.w);
    // a track's bottom edge: that track only, the next one moves down
    L = f.v.layout();
    const y1 = f.v.trackRow(L, 1).y;
    const ec = f.centre(.{ .track_resize = t0 });
    try testing.expectApproxEqAbs(f.v.trackRow(L, 0).y + 48, ec[1], 0.01);
    try drag(&f, ec, .{ ec[0], ec[1] + 40 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 88), f.v.trackRow(L, 0).h);
    try testing.expectEqual(@as(f32, 48), f.v.trackRow(L, 1).h);
    try testing.expectApproxEqAbs(y1 + 40, f.v.trackRow(L, 1).y, 0.01);
    try testing.expect(f.v.findNode(.{ .track_header = t1 }).?.rect.y >= y1 + 40 - 0.01);
    // not below the token minimum
    const ec2 = f.centre(.{ .track_resize = t0 });
    try drag(&f, ec2, .{ ec2[0], ec2[1] - 500 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(f.v.tok.track_h_min, f.v.trackRow(L, 0).h);
    // Option+wheel over the headers scales every height (own heights too)
    try f.ev(.{ .scroll = .{ .x = 40, .y = f.v.trackRow(L, 1).y + 10, .dx = 0, .dy = -100 * @log(@as(f32, 2)), .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    L = f.v.layout();
    try testing.expectApproxEqAbs(@as(f32, 96), L.track_h, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 96), f.v.trackRow(L, 1).h, 0.5);
    try testing.expectApproxEqAbs(2 * f.v.tok.track_h_min, f.v.trackRow(L, 0).h, 0.5);
    try testing.expectEqual(@as(f32, 20), f.v.ppq); // not a zoom
    // double-click the edge: back to the (scaled) default
    const ec3 = f.centre(.{ .track_resize = t0 });
    try f.ev(.{ .pointer_down = .{ .x = ec3[0], .y = ec3[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = ec3[0], .y = ec3[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(L.track_h, f.v.trackRow(L, 0).h, 0.01);
}

test "M5 rack: every device side by side, scrolls when it overflows, selection scrolls into view, widths drag, FX reflow, tree" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const kinds = [_]core.project.DeviceKind{ .eq, .shaper, .compressor, .delay, .saturator, .limiter };
    var ids: [kinds.len]core.Id = undefined;
    for (kinds, 0..) |k, i| ids[i] = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = k } })).created;
    f.v.sel_track = tr;
    gpa.free(try f.frame(.{}));
    var L = f.v.layout();
    const rack = devices_ui.rackRect(&f.v, L, &f.p);
    // all six get a column at least their minimum wide; together wider than the window
    var x_prev: f32 = -1e9;
    for (ids) |id| {
        const c = devices_ui.column(&f.v, L, &f.p, id).?;
        try testing.expect(c.x > x_prev);
        const loc = f.p.findDevice(id).?;
        try testing.expect(c.w >= devices_ui.minWidth(&f.p.tracks.items[loc.track].devices.items[loc.device]));
        x_prev = c.x;
    }
    const tr_p = &f.p.tracks.items[0];
    const max_s = devices_ui.maxScroll(&f.v, L, &f.p, tr_p);
    try testing.expect(max_s > 100);
    try testing.expect(f.v.findNode(.{ .eq_curve = ids[0] }) != null);
    // selecting the last device (its tab) scrolls it fully into view
    try f.click(.{ .device_tab = ids[5] }, .{});
    gpa.free(try f.frame(.{}));
    const c5 = devices_ui.column(&f.v, L, &f.p, ids[5]).?;
    try testing.expect(c5.x >= rack.x and c5.x + c5.w <= rack.x + rack.w + 0.01);
    try testing.expectApproxEqAbs(max_s, f.v.rack_scroll, 0.01);
    try testing.expect(f.v.findNode(.{ .fx_param = .{ .dev = ids[5], .param = 0 } }) != null);
    // wheel over the rack (not on a control) scrolls it back
    const rz = f.centre(.{ .dev_resize = ids[4] });
    try f.ev(.{ .scroll = .{ .x = rz[0], .y = rz[1], .dx = 0, .dy = -5000 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0), f.v.rack_scroll);
    // dragging empty space inside a device pans the rack (and selects that device)
    const c1 = devices_ui.column(&f.v, L, &f.p, ids[1]).?;
    try testing.expectEqualDeep(view.Target{ .device_body = ids[1] }, f.v.hitTest(c1.x + 4, rack.y + 3));
    try drag(&f, .{ c1.x + 4, rack.y + 3 }, .{ c1.x + 4 - 150, rack.y + 3 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 150), f.v.rack_scroll, 0.01);
    try testing.expectEqual(ids[1], f.v.sel_device.?);
    // width: drag a device's right edge; the next device moves with it
    f.v.rack_scroll = 0;
    gpa.free(try f.frame(.{}));
    const comp = devices_ui.column(&f.v, L, &f.p, ids[2]).?;
    const next_x = devices_ui.column(&f.v, L, &f.p, ids[3]).?.x;
    const bar_narrow = f.v.findNode(.{ .fx_param = .{ .dev = ids[2], .param = 0 } }).?.rect.w;
    try testing.expect(bar_narrow < 70); // FX columns share the narrow width instead of clipping
    const ez = f.centre(.{ .dev_resize = ids[2] });
    try testing.expectApproxEqAbs(comp.x + comp.w + devices_ui.sep_w / 2, ez[0], 0.01);
    try f.ev(.{ .pointer_move = .{ .x = ez[0], .y = ez[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.Cursor.resize_ew, f.v.cursor());
    try drag(&f, ez, .{ ez[0] + 300, ez[1] }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(comp.w + 300, devices_ui.column(&f.v, L, &f.p, ids[2]).?.w, 0.01);
    try testing.expectApproxEqAbs(next_x + 300, devices_ui.column(&f.v, L, &f.p, ids[3]).?.x, 0.01);
    try testing.expectEqual(@as(f32, 70), f.v.findNode(.{ .fx_param = .{ .dev = ids[2], .param = 0 } }).?.rect.w); // reflowed wider
    // not below the device's minimum (EQ v2 is wider: scroll that edge into view first)
    f.v.rack_scroll = 300;
    gpa.free(try f.frame(.{}));
    const ez2 = f.centre(.{ .dev_resize = ids[2] });
    try drag(&f, ez2, .{ ez2[0] - 2000, ez2[1] }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(devices_ui.minWidth(&tr_p.devices.items[2]), devices_ui.column(&f.v, L, &f.p, ids[2]).?.w);
    // double-click: auto again
    const ez3 = f.centre(.{ .dev_resize = ids[2] });
    try f.ev(.{ .pointer_down = .{ .x = ez3[0], .y = ez3[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = ez3[0], .y = ez3[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.dev_w.contains(ids[2]));
    try testing.expectApproxEqAbs(comp.w, devices_ui.column(&f.v, L, &f.p, ids[2]).?.w, 0.01);

    // a wide window: auto devices share it, the chain ends at the rack edge, no scrolling
    f.v.resize(4000, 900, 2);
    gpa.free(try f.frame(.{}));
    L = f.v.layout();
    try testing.expectApproxEqAbs(@as(f32, 0), devices_ui.maxScroll(&f.v, L, &f.p, tr_p), 0.01);
    const last = devices_ui.column(&f.v, L, &f.p, ids[5]).?;
    try testing.expectApproxEqAbs(@as(f32, 4000), last.x + last.w, 0.01);
    try testing.expectEqual(@as(f32, 0), f.v.rack_scroll);

    // tree: separators, rack, layout header
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    var have = std.StringHashMap(std.json.Value).init(gpa);
    defer have.deinit();
    for (parsed.value.object.get("nodes").?.array.items) |n| try have.put(n.object.get("id").?.string, n);
    var b: [96]u8 = undefined;
    const bottom = have.get("area.divider.bottom").?;
    try testing.expectEqualStrings("separator", bottom.object.get("role").?.string);
    try testing.expectEqual(@as(i64, @intFromFloat(f.v.layout().panel.h)), bottom.object.get("value").?.object.get("size").?.integer);
    try testing.expect(have.get("area.divider.headers") != null);
    try testing.expect(have.get(try std.fmt.bufPrint(&b, "arrangement.track.{d}.header.resize", .{tr})) != null);
    const dr = have.get(try std.fmt.bufPrint(&b, "device_panel.device.{d}.resize", .{ids[3]})).?;
    try testing.expectEqualStrings("separator", dr.object.get("role").?.string);
    try testing.expect(dr.object.get("value").?.object.get("auto").?.bool);
    try testing.expectEqualStrings("scroll_area", have.get("device_panel.rack").?.object.get("role").?.string);
    const lay = parsed.value.object.get("layout").?.object;
    try testing.expectEqual(@as(i64, 220), lay.get("header_w").?.integer);
    try testing.expect(lay.get("bottom_h") != null and lay.get("bottom_collapsed") != null);
    try testing.expect(parsed.value.object.get("scroll").?.object.get("rack_x") != null);
}

test "M5 piano roll: its own ruler zooms around the pressed time; double-click fits the clip; + / - over it" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    const P = piano.parts(L);
    try testing.expect(P.ruler.h > 0 and P.ruler.y + P.ruler.h <= P.grid.y);
    const rc = f.centre(.pr_ruler);
    const x0 = P.grid.x + 300;
    const q0 = zoom.prQuarterAt(&f.v, P, x0);
    const arr_ppq = f.v.ppq;
    const pr_ppq0 = f.v.pr.ppq;
    try drag(f, .{ x0, rc[1] }, .{ x0, rc[1] + 60 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(pr_ppq0 * @exp(@as(f32, 0.6)), f.v.pr.ppq, 0.01);
    try testing.expectApproxEqAbs(q0, zoom.prQuarterAt(&f.v, P, x0), 1e-3);
    try testing.expectEqual(arr_ppq, f.v.ppq); // per-area zoom (D27)
    // double-click: the clip's 4 beats fill the grid
    try f.ev(.{ .pointer_down = .{ .x = rc[0], .y = rc[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = rc[0], .y = rc[1] } });
    gpa.free(try f.frame(.{}));
    const e = piano.tickX(&f.v, P, 4 * tpq);
    try testing.expect(piano.tickX(&f.v, P, 0) >= P.grid.x and e <= P.grid.x + P.grid.w and e > P.grid.x + P.grid.w - 40);
    // keys zoom the area under the pointer
    const pp = f.v.pr.ppq;
    try f.ev(.{ .pointer_move = .{ .x = P.grid.x + 50, .y = P.grid.y + 50 } });
    try f.ev(.{ .key = .{ .key = .minus } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(pp / 1.5, f.v.pr.ppq, 0.01);
    try testing.expectEqual(arr_ppq, f.v.ppq);
    // tree
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = "piano_roll" });
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"piano_roll.ruler\"") != null);
}

fn treeStates(f: *Fixture, id: []const u8) !?std.json.Parsed(std.json.Value) {
    var aw: std.Io.Writer.Allocating = .init(f.gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{ .root = id });
    const parsed = try std.json.parseFromSlice(std.json.Value, f.gpa, aw.written(), .{});
    for (parsed.value.object.get("nodes").?.array.items) |n| if (std.mem.eql(u8, n.object.get("id").?.string, id)) return parsed;
    parsed.deinit();
    return null;
}

fn stateOf(f: *Fixture, id: []const u8, key: []const u8) !bool {
    const parsed = (try treeStates(f, id)) orelse return error.NodeMissing;
    defer parsed.deinit();
    for (parsed.value.object.get("nodes").?.array.items) |n| if (std.mem.eql(u8, n.object.get("id").?.string, id)) {
        const v = n.object.get("states").?.object.get(key) orelse return false;
        return v.bool;
    };
    return false;
}

test "M5 reactive UI: hover and press states on the right node, cursors, cleared on leave; Tab focus + Return" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const t0 = f.p.tracks.items[0].id;
    var b: [96]u8 = undefined;
    const mute_id = try std.fmt.bufPrint(&b, "arrangement.track.{d}.header.mute", .{t0});
    // hover follows the pointer without a click
    const m = f.centre(.{ .mute = t0 });
    const serial = f.v.hover_serial;
    try f.ev(.{ .pointer_move = .{ .x = m[0], .y = m[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqualDeep(view.Target{ .mute = t0 }, f.v.hover);
    try testing.expect(f.v.hover_serial != serial);
    try testing.expectEqual(T.Cursor.pointing_hand, f.v.cursor());
    try testing.expect(try stateOf(&f, mute_id, "hovered"));
    try testing.expect(!try stateOf(&f, mute_id, "pressed"));
    // a still pointer: no change, no new serial
    const s2 = f.v.hover_serial;
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(s2, f.v.hover_serial);
    // press: pressed on that node until release
    try f.ev(.{ .pointer_down = .{ .x = m[0], .y = m[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expect(try stateOf(&f, mute_id, "pressed"));
    const solo_id = try std.fmt.bufPrint(b[48..], "arrangement.track.{d}.header.solo", .{t0});
    try testing.expect(!try stateOf(&f, solo_id, "pressed"));
    try f.ev(.{ .pointer_up = .{ .x = m[0], .y = m[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!try stateOf(&f, mute_id, "pressed"));
    try testing.expect(try stateOf(&f, mute_id, "hovered"));
    // over a clip: open hand; dragging it: closed hand
    const clip = f.p.tracks.items[1].clips.items[1].id;
    const cc = f.centre(.{ .clip = clip });
    try f.ev(.{ .pointer_move = .{ .x = cc[0], .y = cc[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.Cursor.open_hand, f.v.cursor());
    try testing.expect(!try stateOf(&f, mute_id, "hovered")); // moved on
    try f.ev(.{ .pointer_down = .{ .x = cc[0], .y = cc[1] } });
    try f.ev(.{ .pointer_move = .{ .x = cc[0] + 3, .y = cc[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(T.Cursor.closed_hand, f.v.cursor());
    try f.ev(.{ .pointer_up = .{ .x = cc[0] + 3, .y = cc[1] } });
    gpa.free(try f.frame(.{}));
    // leaving the window clears it
    try f.ev(.{ .pointer_move = .{ .x = -10, .y = -10 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.Target.none, f.v.hover);
    try testing.expectEqual(T.Cursor.arrow, f.v.cursor());
    // keyboard: Tab focuses the first control (ring + tree), Return clicks it
    try f.ev(.{ .key = .{ .key = .tab } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.focus_visible);
    try testing.expectEqual(view.states.Kind.button, view.states.kind(f.v.focus));
    var fb: [128]u8 = undefined;
    const fid = view.states.treeId(&f.v, f.v.focus, &fb);
    try testing.expect(fid.len > 0);
    try testing.expect(try stateOf(&f, fid, "focused"));
    var guard: usize = 0;
    while (!std.meta.eql(f.v.focus, view.Target{ .mute = t0 }) and guard < 200) : (guard += 1) {
        try f.ev(.{ .key = .{ .key = .tab } });
        gpa.free(try f.frame(.{}));
    }
    try testing.expectEqualDeep(view.Target{ .mute = t0 }, f.v.focus);
    const was = f.p.tracks.items[0].mute;
    try f.ev(.{ .key = .{ .key = .enter } });
    const r = try f.frame(.{});
    defer gpa.free(r);
    try testing.expect(f.p.tracks.items[0].mute != was);
    try testing.expect(!hasTransport(r)); // not "go to start"
    // Esc drops the focus
    try f.ev(.{ .key = .{ .key = .escape } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.focus_visible);
}

// ---- Reverb (D61)
test "Reverb panel: Pro-R-style knobs (Space big, centre), display with handles, style/freeze, vertical knob drag, handle drag, wheel Q" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const d = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .reverb } })).created;
    f.v.sel_track = tr;
    f.v.sel_device = d;
    const R = core.fx.reverb;
    var rv: T.ReverbView = .{ .dev = d, .t60_1k = 1.8, .live = true };
    for (&rv.spec_db, 0..) |*x, i| x.* = -30 - @as(f32, @floatFromInt(i)) * 0.3;
    rv.trail_db = rv.spec_db;
    const st: T.Status = .{ .reverb = &.{rv}, .fx_gr = &.{.{ .dev = d, .gr = .{ -18, 0, 0 } }} };
    gpa.free(try f.frame(st));
    gpa.free(try f.frame(st));
    // MCP tree ids
    var idb: [96]u8 = undefined;
    for ([_][]const u8{ "knob.space", "knob.decay_rate", "knob.character", "knob.thickness", "knob.distance", "knob.brightness", "knob.width", "knob.ducking", "knob.predelay", "knob.mix", "display", "handle.decay_low", "handle.decay_mid", "handle.decay_high", "handle.post_low_cut", "handle.post_high_cut", "handle.post_low_shelf", "handle.post_high_shelf", "style.0", "style.2", "freeze", "gate", "wet_only", "predelay_sync", "wet_meter" }) |w|
        try testing.expect(f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.{s}", .{ d, w }), null) != null);
    // Space is the biggest knob and sits between Distance and Brightness
    const sp = f.v.findNode(.{ .rv_knob = .{ .dev = d, .param = R.space } }).?.rect;
    const ds = f.v.findNode(.{ .rv_knob = .{ .dev = d, .param = R.distance } }).?.rect;
    const br = f.v.findNode(.{ .rv_knob = .{ .dev = d, .param = R.brightness } }).?.rect;
    const mx = f.v.findNode(.{ .rv_knob = .{ .dev = d, .param = R.mix } }).?.rect;
    try testing.expect(sp.w > 1.5 * ds.w and ds.x < sp.x and sp.x < br.x and br.x < mx.x);
    // the display sits under the knobs
    const g = f.v.findNode(.{ .rv_display = d }).?.rect;
    std.debug.print("\n[reverb ui] panel h {d}, knob {any}, display {any}\n", .{ f.v.layout().panel.h, sp, g });
    try testing.expect(g.y > sp.y + sp.h and g.h > 55);

    // knob: drag up = more, one coalesced edit stream
    const c = f.centre(.{ .rv_knob = .{ .dev = d, .param = R.space } });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0], .y = c[1] - 30 } });
    try f.ev(.{ .pointer_move = .{ .x = c[0], .y = c[1] - 60 } });
    try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1] - 60 } });
    {
        const r = try f.frame(st);
        defer gpa.free(r);
        var key: ?u64 = null;
        for (r) |q| if (q == .edit and q.edit.cmd == .set_fx_param) {
            if (key) |k| try testing.expectEqual(k, q.edit.coalesce) else key = q.edit.coalesce;
        };
        try testing.expect(key != null and key.? != 0);
    }
    const space = f.p.tracks.items[0].devices.items[0].fx[R.space];
    try testing.expect(space > 1.8 * 1.5);
    // double-click resets
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = c[0], .y = c[1] } });
    gpa.free(try f.frame(st));
    try testing.expectEqual(@as(f32, 1.8), f.p.tracks.items[0].devices.items[0].fx[R.space]);

    // style segment and freeze toggle
    try f.click(.{ .rv_set = .{ .dev = d, .param = R.style, .value = 2 } }, .{});
    gpa.free(try f.frame(st));
    try testing.expectEqual(@as(f32, 2), f.p.tracks.items[0].devices.items[0].fx[R.style]);
    try f.click(.{ .rv_set = .{ .dev = d, .param = R.freeze, .value = 1 } }, .{});
    gpa.free(try f.frame(st));
    try testing.expectEqual(@as(f32, 1), f.p.tracks.items[0].devices.items[0].fx[R.freeze]);

    // decay-high handle: drag down-left = shorter highs from a lower corner
    gpa.free(try f.frame(st));
    const hc = f.centre(.{ .rv_handle = .{ .dev = d, .which = 2 } });
    try drag(&f, hc, .{ hc[0] - 60, hc[1] + 40 }, .{});
    gpa.free(try f.frame(st));
    const dv = f.p.tracks.items[0].devices.items[0].fx;
    try testing.expect(dv[R.eq_high] < 0.8 and dv[R.eq_high_hz] < 6000);
    // wheel on the mid band changes its Q
    const mc = f.centre(.{ .rv_handle = .{ .dev = d, .which = 1 } });
    try f.ev(.{ .pointer_move = .{ .x = mc[0], .y = mc[1] } });
    try f.ev(.{ .scroll = .{ .x = mc[0], .y = mc[1], .dx = 0, .dy = -4 } });
    gpa.free(try f.frame(st));
    try testing.expect(f.p.tracks.items[0].devices.items[0].fx[R.eq_mid_q] > 1.01);
    // hover lights a knob (no square overlay), cursor is a pointing hand
    try f.ev(.{ .pointer_move = .{ .x = c[0], .y = c[1] } });
    gpa.free(try f.frame(st));
    try testing.expect(f.v.hover == .rv_knob);
    try testing.expectEqual(T.Cursor.pointing_hand, f.v.cursor());
}

// ---- Shaper modules (D62)
test "D62 Lane Stack: + Module menu adds a module; select, params, kind, on/off, remove; scope" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const Fake = struct {
        fn read(_: ?*anyopaque, _: core.Id, out: *[2][T.shaper_scope_bins]f32) bool {
            for (0..T.shaper_scope_bins) |i| {
                out[0][i] = 0.5;
                out[1][i] = @as(f32, @floatFromInt(i)) / T.shaper_scope_bins;
            }
            return true;
        }
    };
    f.v.shaper_scope = .{ .read = Fake.read };
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .add_shaper = tr }, .{});
    gpa.free(try f.frame(.{}));
    const sh = f.p.tracks.items[0].devices.items[0].id;
    f.v.sel_device = sh;
    gpa.free(try f.frame(.{}));
    // the menu opens on "+ Module" and closes once a kind is picked
    try testing.expect(f.v.findNode(.{ .shaper_add_kind = .{ .device = sh, .kind = .crush } }) == null);
    try f.click(.{ .shaper_add = sh }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .shaper_add_kind = .{ .device = sh, .kind = .crush } }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.shaper_menu == null);
    const lanes = f.p.tracks.items[0].lanes.items;
    try testing.expectEqual(@as(usize, 1), lanes.len);
    const m = lanes[0].id;
    try testing.expectEqual(sh, lanes[0].host);
    try testing.expectEqual(core.project.ShapeTarget.crush, lanes[0].shape.target);
    // its lane sits in the device panel (not on the track row), under the first module's lane
    const L = f.v.layout();
    const a0 = f.v.findNode(.{ .shape_area = sh }).?.rect;
    const a1 = f.v.findNode(.{ .shape_area = m }).?.rect;
    try testing.expect(a1.y >= L.panel.y and a1.y > a0.y);
    // select it: its params show in the param row; drag the first (Bits) to the far right
    try f.click(.{ .shape_select = m }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(m, f.v.sel_shape.?);
    const pr = f.v.findNode(.{ .shaper_param = .{ .target = m, .param = 0 } }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = pr.x + 1, .y = pr.y + pr.h / 2 } });
    try f.ev(.{ .pointer_move = .{ .x = pr.x + pr.w + 40, .y = pr.y + pr.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = pr.x + pr.w + 40, .y = pr.y + pr.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 16), f.p.tracks.items[0].lanes.items[0].shape.p[0]);
    // the Anti-alias toggle flips on click
    try f.click(.{ .shaper_param = .{ .target = m, .param = 2 } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0), f.p.tracks.items[0].lanes.items[0].shape.p[2]);
    // kind chip: crush → liquid with liquid's defaults
    try f.click(.{ .shape_chip_target = m }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.ShapeTarget.liquid, f.p.tracks.items[0].lanes.items[0].shape.target);
    try testing.expectEqual(core.project.moduleDefaults(.liquid), f.p.tracks.items[0].lanes.items[0].shape.p);
    // on/off for a hosted module and for the device's first module
    try f.click(.{ .shape_toggle = m }, .{});
    try f.click(.{ .shape_toggle = sh }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.p.tracks.items[0].lanes.items[0].on);
    try testing.expect(!f.p.tracks.items[0].devices.items[0].shape_on);
    // remove
    try f.click(.{ .shaper_module_remove = m }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), f.p.tracks.items[0].lanes.items.len);
    try testing.expect(f.v.sel_shape == null);
}

test "D62 arrangement: track lanes take every module kind; hosted modules stay off the timeline" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.rows.all_hidden = true; // D192: the editor over the clips shows when the rows are folded away
    const tr = f.p.tracks.items[0].id;
    const sh = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .shaper } })).created;
    const hosted = (try f.p.apply(gpa, .{ .add_shaper_module = .{ .device = sh, .target = .pitch } })).created;
    const lane = (try f.p.apply(gpa, .{ .add_shaper_lane = .{ .track = tr, .target = .noise } })).created;
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .shape_chip_target = lane }) != null);
    try testing.expect(f.v.findNode(.{ .shape_chip_target = hosted }) == null);
    // the chip walks all ten kinds (shift = back) and resets params to the kind's defaults
    try f.click(.{ .shape_chip_target = lane }, .{ .shift = true });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.ShapeTarget.pitch, f.p.tracks.items[0].lanes.items[1].shape.target);
    try testing.expectEqual(core.project.moduleDefaults(.pitch), f.p.tracks.items[0].lanes.items[1].shape.p);
}

test "D63 Lane Stack: preset curves by category, curve input cycles lanes / LFOs / automation" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const sh = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .shaper } })).created;
    const lane = (try f.p.apply(gpa, .{ .add_shaper_lane = .{ .track = tr, .target = .pan } })).created;
    const lfo = (try f.p.apply(gpa, .{ .add_modulator = .{ .track = tr, .kind = .lfo } })).created;
    f.v.sel_track = tr;
    f.v.sel_device = sh;
    gpa.free(try f.frame(.{}));
    // presets: open, next category (pumps), pick "Pump"
    try f.click(.{ .shaper_preset_menu = sh }, .{});
    gpa.free(try f.frame(.{}));
    try f.click(.{ .shaper_preset_cat = sh }, .{});
    gpa.free(try f.frame(.{}));
    const pump = core.project.curvePresetIndex("Pump").?;
    try testing.expect(f.v.findNode(.{ .shaper_preset = .{ .target = sh, .preset = 0 } }) == null); // gates hidden now
    try f.click(.{ .shaper_preset = .{ .target = sh, .preset = pump } }, .{});
    gpa.free(try f.frame(.{}));
    const s = f.p.tracks.items[0].devices.items[0].shape;
    try testing.expectEqual(@as(u8, 3), s.n);
    try testing.expectEqual(@as(f32, 0.35), s.points[1].x);
    try testing.expectEqual(core.project.ShapeTarget.volume, s.target);
    // input: own → the pan lane → the LFO → own
    try f.click(.{ .shaper_input = sh }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(lane, f.p.tracks.items[0].devices.items[0].shape.input);
    try f.click(.{ .shaper_input = sh }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(lfo, f.p.tracks.items[0].devices.items[0].shape.input);
    try f.click(.{ .shaper_input = sh }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(core.project.none, f.p.tracks.items[0].devices.items[0].shape.input);
}

test "D69: T toggles take lanes (adds one), drag on a lane comps the range, link badge makes unique" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tid = f.p.tracks.items[0].id;
    try f.click(.{ .takes_toggle = tid }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{})); // rows recompute next frame
    try testing.expect(f.p.tracks.items[0].show_lanes);
    try testing.expectEqual(@as(usize, 1), f.p.tracks.items[0].playlists.items.len);
    const pl = f.p.tracks.items[0].playlists.items[0].id;
    // the second track moved down by one lane
    const lane = f.v.findNode(.{ .take_lane = pl }) orelse return error.TestUnexpectedResult;
    const row1 = f.v.findNode(.{ .track_header = f.p.tracks.items[1].id }).?;
    try testing.expect(row1.rect.y >= lane.rect.y + lane.rect.h - 1);
    // a take on the lane over bars 2..3 (ticks 4..12 quarters)
    const take = (try f.p.apply(gpa, .{ .add_clip = .{ .track = tid, .media = 1, .start = 4 * tpq, .length = 8 * tpq, .name = Name.from("take") } })).created;
    _ = try f.p.apply(gpa, .{ .set_clip_lane = .{ .clip = take, .lane = pl } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .clip = take }) != null); // drawn in the lane
    // drag on the lane from quarter 2 to quarter 6 (snapped): comps that range into the main playlist
    const L = f.v.layout();
    const y = lane.rect.y + 4; // the lane's top strip, above the clip body
    const x0 = f.v.tickToX(L, 2 * tpq);
    const x1 = f.v.tickToX(L, 6 * tpq);
    try f.ev(.{ .pointer_down = .{ .x = x0, .y = y } });
    try f.ev(.{ .pointer_move = .{ .x = x1, .y = y } });
    try f.ev(.{ .pointer_up = .{ .x = x1, .y = y } });
    const reqs = try f.frame(.{});
    defer gpa.free(reqs);
    var comp = false;
    for (reqs) |r| if (r == .edit and r.edit.cmd == .comp_playlist) {
        comp = true;
        try testing.expectEqual(pl, r.edit.cmd.comp_playlist.playlist);
    };
    try testing.expect(comp);
    var piece = false;
    for (f.p.tracks.items[0].clips.items) |c| piece = piece or (c.lane == core.project.none and c.start == 4 * tpq and c.length == 2 * tpq);
    try testing.expect(piece);
    // a linked duplicate shows the badge on both; clicking it makes that clip unique
    const a = f.p.tracks.items[1].clips.items[0].id;
    const b = (try f.p.apply(gpa, .{ .duplicate_clip = .{ .clip = a, .start = 24 * tpq } })).created;
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.findNode(.{ .link_badge = a }) != null);
    try f.click(.{ .link_badge = b }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), core.project.linkCount(&f.p, b));
}

test "UX audit F2: a crowded rack scrolls instead of cutting an FX device's parameter column" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const kinds = [_]core.project.DeviceKind{ .eq, .compressor, .limiter, .multiband, .delay, .saturator, .reverb, .tune, .shaper };
    var ids: [kinds.len]core.Id = undefined;
    for (kinds, 0..) |k, i| ids[i] = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = k } })).created;
    f.v.sel_track = tr;
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    for (ids, kinds) |id, k| {
        const fk = core.project.fxKind(k) orelse continue;
        if (k == .reverb) continue;
        const c = devices_ui.column(&f.v, L, &f.p, id).?;
        // every parameter bar lies fully inside its device column, at its full width
        for (0..core.fx.panelCount(fk)) |pi| {
            const n = f.v.findNode(.{ .fx_param = .{ .dev = id, .param = @intCast(pi) } }) orelse return error.MissingParam;
            try testing.expect(n.rect.x >= c.x - 0.01 and n.rect.x + n.rect.w <= c.x + c.w + 0.01);
            try testing.expect(n.rect.w >= 40);
        }
    }
}

test "UX audit F1: track names end with an ellipsis before the header chips" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    var buf: [4]draw.Instance = undefined;
    const e = f.v.emitter(&buf);
    const long = "2-looperman-l-6643862-0387058-firez-piano-loop";
    const w = e.measure(.sm, "2-looperman");
    const cut = view.fitPrefix(&e, .sm, long, w);
    try testing.expect(cut.len < long.len and cut.len > 0);
    try testing.expect(e.measure(.sm, cut) + e.measure(.sm, "\u{2026}") <= w + 0.01);
    try testing.expectEqualStrings("Main", view.fitPrefix(&e, .sm, "Main", w));
    // the name stops left of the automation toggle, and of the fold chip on a group
    const row = draw.Rect{ .x = 0, .y = 0, .w = 220, .h = 48 };
    const H = view.headerParts(row, 220);
    try testing.expect(mixer_ui.nameRight(.normal, row, 220) < H.mute.x - 36);
    try testing.expect(mixer_ui.nameRight(.group, row, 220) < mixer_ui.nameRight(.normal, row, 220));
}

/// UX audit F3 helper: interactive nodes on screen whose MCP tree id is missing or absent from
/// `ui_get_tree` (so MCP cannot see, hover-report or drive them). Returns the count; prints them.
fn treeGaps(f: *Fixture, print: bool) !usize {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const tree = aw.written();
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(testing.allocator);
    var gaps: usize = 0;
    for (f.v.nodes.items) |n| {
        if (states_ui.kind(n.target) == .none) continue;
        const r = n.rect.intersect(n.clip);
        if (r.w <= 1 or r.h <= 1) continue;
        const tag = @intFromEnum(std.meta.activeTag(n.target));
        if ((try seen.getOrPut(testing.allocator, tag)).found_existing) continue;
        var b: [160]u8 = undefined;
        const id = states_ui.treeId(&f.v, n.target, &b);
        var q: [180]u8 = undefined;
        const needle = std.fmt.bufPrint(&q, "\"id\":\"{s}\"", .{id}) catch continue;
        if (id.len == 0 or std.mem.indexOf(u8, tree, needle) == null) {
            gaps += 1;
            if (print) std.debug.print("[tree gap] {t} id='{s}'\n", .{ std.meta.activeTag(n.target), id });
        }
    }
    return gaps;
}

test "UX audit F3: every interactive node on screen has its MCP tree id" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    const ids = [_]core.Id{ f.p.tracks.items[0].id, f.p.tracks.items[1].id, f.p.tracks.items[2].id, f.p.tracks.items[3].id };
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = ids[0], .role = .group } });
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = ids[3], .role = .ret } });
    for (ids[1..3]) |c| _ = try f.p.apply(gpa, .{ .set_track_parent = .{ .track = c, .parent = ids[0] } });
    f.v.tok.track_h = 68;
    for ([_]core.project.DeviceKind{ .eq, .compressor, .reverb, .tune, .shaper }) |k| _ = try f.p.apply(gpa, .{ .add_device = .{ .track = ids[1], .kind = k } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .clip = f.p.tracks.items[1].clips.items[0].id }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), try treeGaps(&f, true));
    // F8: the automation strip (modulators of every kind, a lane with a point)
    for ([_]core.project.ModulatorKind{ .lfo, .envelope_follower, .macro }) |k| _ = try f.p.apply(gpa, .{ .add_modulator = .{ .track = ids[2], .kind = k } });
    const lane = (try f.p.apply(gpa, .{ .add_auto_lane = .{ .track = ids[2], .addr = .{ .owner = ids[2], .param = core.project.params.track_gain } } })).created;
    _ = try f.p.apply(gpa, .{ .add_auto_point = .{ .lane = lane, .tick = 4 * tpq, .value = 0.5 } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .auto_toggle = ids[2] }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 0), try treeGaps(&f, true));
}

test "UX audit: ui_get_tree reports the pointer and its cursor (MCP can check cursors)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    for ([_]struct { view.Target, []const u8 }{ .{ .{ .mute = tr }, "pointing_hand" }, .{ .{ .track_resize = tr }, "resize_ns" }, .{ .{ .clip = f.p.tracks.items[0].clips.items[0].id }, "open_hand" } }) |c| {
        const m = f.centre(c[0]);
        try f.ev(.{ .pointer_move = .{ .x = m[0], .y = m[1] } });
        gpa.free(try f.frame(.{}));
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(c[1], parsed.value.object.get("pointer").?.object.get("cursor").?.string);
    }
}

test "UX audit F6: header gain, pan and tempo follow a vertical drag as well as a horizontal one" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    const g = f.centre(.{ .gain = tr });
    try drag(&f, g, .{ g[0], g[1] - 20 }, .{}); // up raises
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].gain_db > 0);
    const pn = f.centre(.{ .pan = tr });
    try drag(&f, pn, .{ pn[0], pn[1] + 10 }, .{}); // down = left
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].pan < 0);
    const tp = f.centre(.tempo);
    const bpm0 = f.p.tempo_bpm;
    try drag(&f, tp, .{ tp[0] + 10, tp[1] }, .{}); // right raises
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tempo_bpm > bpm0);
}

test "UX audit F7: tracks inside a folded group are not visible in the tree" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 3);
    defer f.deinit();
    const g = f.p.tracks.items[0].id;
    const c = f.p.tracks.items[1].id;
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    _ = try f.p.apply(gpa, .{ .set_track_parent = .{ .track = c, .parent = g } });
    gpa.free(try f.frame(.{}));
    try f.click(.{ .fold = g }, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    var b: [64]u8 = undefined;
    const pre = try std.fmt.bufPrint(&b, "arrangement.track.{d}", .{c});
    var n_child: usize = 0;
    for (parsed.value.object.get("nodes").?.array.items) |n| {
        const id = n.object.get("id").?.string;
        const vis = n.object.get("states").?.object.get("visible").?.bool;
        if (std.mem.startsWith(u8, id, pre) and (id.len == pre.len or id[pre.len] == '.')) {
            n_child += 1;
            try testing.expect(!vis);
        }
    }
    try testing.expect(n_child > 4);
}

test "UX audit F8 probe: every Tab stop has a tree id" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 4);
    defer f.deinit();
    const g = f.p.tracks.items[0].id;
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = g, .role = .group } });
    _ = try f.p.apply(gpa, .{ .set_track_parent = .{ .track = f.p.tracks.items[1].id, .parent = g } });
    _ = try f.p.apply(gpa, .{ .set_track_role = .{ .track = f.p.tracks.items[3].id, .role = .ret } });
    gpa.free(try f.frame(.{}));
    var missing: usize = 0;
    for (0..40) |_| {
        states_ui.focusNext(&f.v);
        var b: [160]u8 = undefined;
        if (states_ui.treeId(&f.v, f.v.focus, &b).len == 0) {
            missing += 1;
            std.debug.print("[focus gap] {any}\n", .{f.v.focus});
        }
    }
    try testing.expectEqual(@as(usize, 0), missing);
}

test "UX audit F9: a press just outside a compact header button still hits it" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const tr = f.p.tracks.items[0].id;
    const m = f.v.findNode(.{ .mute = tr }).?.rect;
    // 2 pt below the 15 pt high M button: the header, before; M now
    try testing.expectEqualDeep(view.Target{ .mute = tr }, f.v.hitTest(m.x + m.w / 2, m.y + m.h + 2));
    // far from any button: still the header
    try testing.expectEqualDeep(view.Target{ .track_header = tr }, f.v.hitTest(40, m.y + m.h + 2));
    // between M and S the nearer one wins; exact hits are unchanged
    const s = f.v.findNode(.{ .solo = tr }).?.rect;
    try testing.expectEqualDeep(view.Target{ .solo = tr }, f.v.hitTest(s.x + 1, s.y + 1));
    try f.click(.{ .mute = tr }, .{});
    gpa.free(try f.frame(.{}));
}

test "UX audit F11: a newly installed project starts without the old project's id-keyed view state" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    gpa.free(try f.frame(.{}));
    try f.click(.{ .auto_toggle = tr }, .{});
    try f.click(.{ .track_header = tr }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.auto_open.contains(tr));
    try testing.expect(f.v.sel_track != null);
    f.v.forgetProject();
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.auto_open.contains(tr));
    try testing.expect(f.v.sel_track == null);
    try testing.expectEqual(@as(f32, 0), f.v.scroll_y);
}

test "UX audit F13: a press on an FX bar never changes the value; a vertical drag does" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    const c = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = .compressor } })).created;
    f.v.sel_track = tr;
    gpa.free(try f.frame(.{}));
    const tgt = view.Target{ .fx_param = .{ .dev = c, .param = core.fx.comp.threshold } };
    const r = f.v.findNode(tgt).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = r.x + 2, .y = r.y + r.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = r.x + 2, .y = r.y + r.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, -18), f.p.tracks.items[0].devices.items[0].fx[core.fx.comp.threshold]);
    const m = f.centre(tgt);
    try drag(&f, m, .{ m[0], m[1] - 20 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[0].devices.items[0].fx[core.fx.comp.threshold] > -18);
}

test "polish: a device-area height saved in a tall window is fitted to a smaller one" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    f.v.bottom_h[0] = 570; // as workspaces.zon restores it
    f.v.resize(1024, 640, 2);
    gpa.free(try f.frame(.{}));
    const L = f.v.layout();
    try testing.expect(L.arr.h >= 120);
    try testing.expect(L.panel.h >= 194); // still a usable device area
    // a live drag may still take the area up to the ruler (M5)
    const c = f.centre(.{ .divider = .bottom });
    try drag(&f, .{ 600, c[1] }, .{ 600, 0 }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0), f.v.layout().arr.h);
}

test "polish-2: the tree stays valid JSON with analysis devices reading silence (no inf/NaN)" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = f.p.tracks.items[0].id;
    var views: [5]T.AnalysisView = undefined;
    for ([_]core.project.DeviceKind{ .scope, .correlation, .spectrum, .loudness, .width }, 0..) |k, i| {
        const id = (try f.p.apply(gpa, .{ .add_device = .{ .track = tr, .kind = k } })).created;
        views[i] = .{ .dev = id, .live = true, .corr = std.math.nan(f32), .width = std.math.nan(f32), .balance = std.math.nan(f32), .range = -std.math.inf(f32), .spec_db = @splat(-std.math.inf(f32)), .band_width = @splat(std.math.nan(f32)) };
    }
    f.v.sel_track = tr;
    gpa.free(try f.frame(.{ .analysis = &views }));
    gpa.free(try f.frame(.{ .analysis = &views }));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try f.v.writeTree(&aw.writer, &f.p, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
}

// ------------------------------------------------------------------ MIDI depth

test "MIDI depth: fold rows, tools strip (quantise+swing, glue, split, strum, arp, humanise, legato), every tool one command" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    // fold without a scale: only the clip's two keys are rows; with C major: the 75 in-scale keys
    try f.click(.pr_fold, .{});
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pr.fold);
    try testing.expectEqual(@as(u8, 2), f.v.pr.n_rows);
    const P = piano.parts(f.v.layout());
    try testing.expectEqual(piano.keyY(&f.v, P, 64) + f.v.pr.key_h, piano.keyY(&f.v, P, 60)); // adjacent rows
    try testing.expectEqual(@as(i32, 60), piano.yKey(&f.v, P, piano.keyY(&f.v, P, 60) + 1));
    f.v.pr.mode = .major;
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 75), f.v.pr.n_rows);
    f.v.pr.mode = .off;
    try f.click(.pr_fold, .{});
    gpa.free(try f.frame(.{}));
    // every tools-strip action emits exactly one batch command over the whole clip (no selection)
    const Case = struct { view.PrAct, std.meta.Tag(core.Command) };
    inline for ([_]Case{ .{ .quantize, .quantize_notes }, .{ .humanize, .humanize_notes }, .{ .legato, .legato_notes }, .{ .glue, .glue_notes }, .{ .split, .split_notes }, .{ .strum, .strum_notes }, .{ .arp, .arpeggiate_notes } }) |cs| {
        gpa.free(try f.frame(.{}));
        try f.click(.{ .pr_act = cs[0] }, .{});
        const r = try f.frame(.{});
        defer gpa.free(r);
        if (edits(r, cs[1]) != 1) std.debug.print("tool {s}: {d} commands\n", .{ @tagName(cs[0]), edits(r, cs[1]) });
        try testing.expectEqual(@as(usize, 1), edits(r, cs[1]));
    }
    // swing chip cycles 0 → 25 % and quantise then carries it
    try f.click(.{ .pr_act = .swing }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 0.25), f.v.pr.swing);
    try f.click(.{ .pr_act = .quantize }, .{});
    const r = try f.frame(.{});
    defer gpa.free(r);
    for (r) |q| if (q == .edit and q.edit.cmd == .quantize_notes) try testing.expectEqual(@as(f32, 0.25), q.edit.cmd.quantize_notes.swing);
}

test "MIDI depth: lanes — release velocity, an MPE pitch curve point added/dragged/removed, a CC lane drawn as automation" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const P = piano.parts(f.v.layout());
    const nt = &f.p.tracks.items[2].notes.items;
    // release lane: dragging the stem to the bottom sets note-off velocity, not velocity
    try f.click(.{ .pr_act = .lane }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(piano.LaneKind.release, f.v.pr.lane);
    const vs = f.centre(.{ .piano_vel = m.n1 });
    try f.ev(.{ .pointer_down = .{ .x = vs[0], .y = vs[1] } });
    try f.ev(.{ .pointer_move = .{ .x = vs[0], .y = P.vel.y + P.vel.h } });
    try f.ev(.{ .pointer_up = .{ .x = vs[0], .y = P.vel.y + P.vel.h } });
    gpa.free(try f.frame(.{}));
    try testing.expect(nt.*[0].release < 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.8), nt.*[0].velocity, 1e-6);
    // pitch lane: click in the middle of note 1 at the top adds a point (+24 st max shown)
    f.v.pr.lane = .pitch;
    gpa.free(try f.frame(.{}));
    const x = piano.tickX(&f.v, P, @divTrunc(tpq, 2));
    try f.ev(.{ .pointer_down = .{ .x = x, .y = P.vel.y + 4 } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = P.vel.y + 4 } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 1), nt.*[0].pitch_curve.n);
    const pt = nt.*[0].pitch_curve.point(.pitch, 0);
    try testing.expectApproxEqAbs(@as(f32, 0.5), pt.t, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 2), pt.v, 0.01); // the lane fits ±2 st until bends get larger
    gpa.free(try f.frame(.{}));
    const c = f.centre(.{ .pr_curve_pt = .{ .note = m.n1, .idx = 0 } });
    try f.ev(.{ .pointer_down = .{ .x = c[0], .y = c[1] } });
    try f.ev(.{ .pointer_move = .{ .x = c[0], .y = P.vel.y + P.vel.h / 2 } });
    try f.ev(.{ .pointer_up = .{ .x = c[0], .y = P.vel.y + P.vel.h / 2 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0), nt.*[0].pitch_curve.point(.pitch, 0).v, 0.3);
    gpa.free(try f.frame(.{}));
    const c2 = f.centre(.{ .pr_curve_pt = .{ .note = m.n1, .idx = 0 } });
    try f.ev(.{ .pointer_down = .{ .x = c2[0], .y = c2[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = c2[0], .y = c2[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 0), nt.*[0].pitch_curve.n);
    // CC 1 lane: the first click creates the automation lane, the point lands next frame
    f.v.pr.lane = .cc;
    f.v.pr.cc = 1;
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .pointer_down = .{ .x = x, .y = P.vel.y + 4 } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = P.vel.y + 4 } });
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const al = piano.ccLane(&f.p, m.track, 1) orelse return error.NoLane;
    var pts: usize = 0;
    for (f.p.tracks.items) |tr| for (tr.auto_points.items) |q| if (q.lane == al.id) {
        pts += 1;
        try testing.expectEqual(4 * tpq + @divTrunc(tpq, 2), q.tick); // song time (clip starts at bar 2)
        try testing.expectEqual(@as(f32, 1), q.value);
    };
    try testing.expectEqual(@as(usize, 1), pts);
}

test "MIDI depth: keyboard — ⌥ arrows length/velocity, scale steps, Tab walks notes, 0 mutes, B tool, ⌘1/⌘2 grid, ⌘E/⌘G" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const nt = &f.p.tracks.items[2].notes.items;
    const G = piano.parts(f.v.layout()).grid;
    try f.ev(.{ .pointer_move = .{ .x = G.x + G.w - 4, .y = G.y + 4 } }); // the roll has the keyboard
    try f.ev(.{ .key = .{ .key = .tab } }); // nothing selected → first note
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pr.sel.contains(m.n1));
    try f.ev(.{ .key = .{ .key = .tab } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pr.sel.contains(m.n2) and !f.v.pr.sel.contains(m.n1));
    try f.ev(.{ .key = .{ .key = .tab, .mods = .{ .shift = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pr.sel.contains(m.n1));
    try f.ev(.{ .key = .{ .key = .right, .mods = .{ .alt = true } } }); // longer by the grid (1/16)
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(tpq + @divTrunc(tpq, 4), nt.*[0].length);
    try f.ev(.{ .key = .{ .key = .down, .mods = .{ .alt = true } } }); // velocity − 8
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@as(f32, 0.8 - 8.0 / 127.0), nt.*[0].velocity, 1e-4);
    f.v.pr.mode = .major; // C → D in C major
    try f.ev(.{ .key = .{ .key = .up } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 62), nt.*[0].key);
    try f.ev(.{ .key = .{ .key = .digit0 } });
    gpa.free(try f.frame(.{}));
    try testing.expect(nt.*[0].mute);
    try f.ev(.{ .key = .{ .key = .b } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(view.PrTool.select, f.v.pr.tool);
    try f.ev(.{ .key = .{ .key = .digit1, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@divTrunc(tpq, 8), f.v.pr.grid);
    // ⌘E chops the selected note at the (now 1/32) grid; ⌘G glues the pieces back
    try f.ev(.{ .key = .{ .key = .e, .mods = .{ .cmd = true } } });
    var r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .split_notes));
    gpa.free(r);
    try testing.expect(nt.len > 3);
    try f.ev(.{ .key = .{ .key = .a, .mods = .{ .cmd = true } } });
    try f.ev(.{ .key = .{ .key = .g, .mods = .{ .cmd = true } } });
    r = try f.frame(.{});
    try testing.expectEqual(@as(usize, 1), edits(r, .glue_notes));
    gpa.free(r);
    try testing.expectEqual(@as(usize, 2), nt.len);
}

// ------------------------------------------------------------------ native instruments

test "instruments: drum rack pads (select, audition, pad chain drag, drop files), sampler zone map, specimen orb drag, step rows = pad names" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const P = core.project;
    const F = core.fx;
    const tr = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Drums"), .kind = .midi } })).created;
    const d = (try f.p.apply(gpa, .{ .set_instrument = .{ .track = tr, .kind = .drums } })).created;
    const ti = f.p.trackIndex(tr).?;
    _ = try f.p.apply(gpa, .{ .add_zone = .{ .device = d, .media = 1, .pad = 2 } });
    _ = try f.p.apply(gpa, .{ .set_pad = .{ .pad = f.p.tracks.items[ti].pads.items[2].id, .name = Name.from("Snare") } });
    f.v.sel_track = tr;
    f.v.sel_device = d;
    gpa.free(try f.frame(.{ .fx_gr = &.{.{ .dev = d, .gr = .{ 0.3, 2, 100 } }} }));
    // 16 pads; pad 2 is lit (the readout says it was hit) and has its sample
    for (0..16) |i| try testing.expect(f.v.findNode(.{ .inst_pad = .{ .dev = d, .index = @intCast(i) } }) != null);
    var idb: [64]u8 = undefined;
    const p2 = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.pad.2", .{d}), null).?;
    try testing.expect(std.mem.indexOf(u8, p2.o.value, "\"sample\":true") != null and std.mem.indexOf(u8, p2.o.value, "\"lit\":true") != null);
    // click pad 5: selected, auditions its note, note-off on release
    try f.click(.{ .inst_pad = .{ .dev = d, .index = 5 } }, .{});
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        var on = false;
        var off = false;
        for (r) |q| if (q == .audition) {
            if (q.audition.on and q.audition.key == 41) on = true;
            if (!q.audition.on and q.audition.key == 41) off = true;
        };
        try testing.expect(on and off);
    }
    const pad5 = f.p.tracks.items[ti].pads.items[5].id;
    try testing.expectEqual(pad5, f.v.inst_pad_sel.?);
    // the selected pad's chain: drag its gain down (one coalesced edit), double-click resets
    const gn = f.v.findNode(.{ .pad_param = .{ .pad = pad5, .param = F.pad.gain } }).?.rect;
    try f.ev(.{ .pointer_down = .{ .x = gn.x + gn.w / 2, .y = gn.y + 4 } });
    try f.ev(.{ .pointer_move = .{ .x = gn.x + gn.w / 2, .y = gn.y + 40 } });
    try f.ev(.{ .pointer_up = .{ .x = gn.x + gn.w / 2, .y = gn.y + 40 } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.p.tracks.items[ti].pads.items[5].p[F.pad.gain] < -1);
    // filter is a choice: a click cycles
    try f.click(.{ .pad_param = .{ .pad = pad5, .param = F.pad.filter } }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(f32, 1), f.p.tracks.items[ti].pads.items[5].p[F.pad.filter]);
    // files dropped on pad 7: an inst_sample request for that device and pad
    const c7 = f.centre(.{ .inst_pad = .{ .dev = d, .index = 7 } });
    const paths = [_][]const u8{ "/tmp/a.wav", "/tmp/b.wav" };
    try f.ev(.{ .file_drop = .{ .x = c7[0], .y = c7[1], .paths = &paths } });
    {
        const r = try f.frame(.{});
        defer gpa.free(r);
        var hit = false;
        for (r) |q| if (q == .inst_sample) {
            hit = q.inst_sample.device == d and q.inst_sample.pad.? == 7 and q.inst_sample.paths.len == 2;
        };
        try testing.expect(hit);
    }
    // step sequencer rows on a drum-rack clip are the pads, named
    const clip = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = tr, .start = 0, .length = 4 * tpq } })).created;
    const g = @import("pattern_ui.zig").grid(&f.p, clip).?;
    try testing.expectEqual(@as(usize, 16), g.n_rows);
    try testing.expectEqualStrings("Snare", @import("pattern_ui.zig").padName(&f.p.tracks.items[ti], 38).?);

    // sampler: zone map lists its zones
    const t2 = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Keys"), .kind = .midi } })).created;
    const s = (try f.p.apply(gpa, .{ .set_instrument = .{ .track = t2, .kind = .sampler } })).created;
    _ = try f.p.apply(gpa, .{ .add_zone = .{ .device = s, .media = 1, .lo_key = 40, .hi_key = 70, .root = 57 } });
    f.v.sel_track = t2;
    f.v.sel_device = s;
    gpa.free(try f.frame(.{}));
    const zm = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.zones", .{s}), null).?;
    try testing.expect(std.mem.indexOf(u8, zm.o.value, "\"keys\":[40,70]") != null);
    try testing.expect(f.v.findNode(.{ .fx_param = .{ .dev = s, .param = F.sampler.cutoff } }) != null);

    // specimen: the orb shows the engine readouts; dragging it moves morph (x) and grow (y)
    const t3 = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Alien"), .kind = .midi } })).created;
    const sp = (try f.p.apply(gpa, .{ .set_instrument = .{ .track = t3, .kind = .specimen } })).created;
    f.v.sel_track = t3;
    f.v.sel_device = sp;
    gpa.free(try f.frame(.{ .fx_gr = &.{.{ .dev = sp, .gr = .{ 0.12, 1834.5, -0.4 } }} }));
    const ob = f.v.lk.byId(try std.fmt.bufPrint(&idb, "device_panel.device.{d}.orb", .{sp}), null).?;
    try testing.expect(std.mem.indexOf(u8, ob.o.value, "\"centroid_hz\":1834.5") != null);
    const oc = f.centre(.{ .inst_orb = sp });
    try f.ev(.{ .pointer_down = .{ .x = oc[0], .y = oc[1] } });
    try f.ev(.{ .pointer_move = .{ .x = oc[0] + 110, .y = oc[1] - 40 } });
    try f.ev(.{ .pointer_up = .{ .x = oc[0] + 110, .y = oc[1] - 40 } });
    gpa.free(try f.frame(.{}));
    const sd = f.p.tracks.items[f.p.trackIndex(t3).?].devices.items[0];
    try testing.expectApproxEqAbs(@as(f32, 0.5), sd.fx[F.specimen.morph], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.3 + 0.25), sd.fx[F.specimen.grow], 0.01);
    _ = P;
}

// ------------------------------------------------------------------ D93 playful notes

test "D93 piano roll: draw-and-stretch, alt-drag duplicate, wheel velocity, ⌥ quick actions, ⌘↑ octave, ⌘J join, ⌘4 snap, radial note menu, colour chip" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    f.v.pr.key_h = 10; // this test is not about zoom (D93 made 16 pt the default)
    piano.open(&f.v, &f.p, m.clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const P = piano.parts(f.v.layout());
    const ti = f.p.trackIndex(m.track).?;
    const nt = &f.p.tracks.items[ti].notes.items;
    // draw-and-stretch: press at beat 2 on G, drag to the end of beat 3: one note, 2 beats long
    const x0 = piano.tickX(&f.v, P, 2 * tpq) + 2;
    const y0 = piano.keyY(&f.v, P, 67) + 4;
    try f.ev(.{ .pointer_down = .{ .x = x0, .y = y0 } });
    gpa.free(try f.frame(.{}));
    const x1 = piano.tickX(&f.v, P, 4 * tpq) - 3;
    try f.ev(.{ .pointer_move = .{ .x = x1, .y = y0 } });
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .pointer_up = .{ .x = x1, .y = y0 } });
    gpa.free(try f.frame(.{}));
    const placed = for (f.p.tracks.items[ti].notes.items) |n| {
        if (n.key == 67) break n;
    } else return error.NotPlaced;
    try testing.expectEqual(2 * tpq, placed.length);
    try testing.expectEqual(2 * tpq, f.v.pr.note_len); // remembered for the next click
    // wheel over n1: velocity up by 4/127
    const v0 = nt.*[0].velocity;
    const c1 = f.centre(.{ .piano_note = m.n1 });
    try f.ev(.{ .scroll = .{ .x = c1[0], .y = c1[1], .dx = 0, .dy = -1 } });
    gpa.free(try f.frame(.{}));
    try testing.expectApproxEqAbs(@round((v0 + 4.0 / 127.0) * 127) / 127, nt.*[0].velocity, 1e-4);
    // alt-drag n1 one beat right: a copy lands there, the original stays
    const before = nt.len;
    try f.ev(.{ .pointer_down = .{ .x = c1[0], .y = c1[1], .mods = .{ .alt = true } } });
    try f.ev(.{ .pointer_move = .{ .x = c1[0] + f.v.pr.ppq * 3, .y = c1[1] } });
    try f.ev(.{ .pointer_up = .{ .x = c1[0] + f.v.pr.ppq * 3, .y = c1[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(before + 1, nt.len);
    try testing.expectEqual(@as(core.Tick, 0), nt.*[0].tick);
    // select n1 + n2: ⌥R reverses (n2 now first), ⌘↑ moves both an octave, ⌥= doubles
    f.v.pr.sel.clearRetainingCapacity();
    try f.v.pr.sel.put(gpa, m.n1, {});
    try f.v.pr.sel.put(gpa, m.n2, {});
    try f.ev(.{ .key = .{ .key = .r, .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(tpq, nt.*[0].tick);
    try f.ev(.{ .key = .{ .key = .up, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(u8, 72), nt.*[0].key);
    try f.ev(.{ .key = .{ .key = .equal, .mods = .{ .alt = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(2 * tpq, nt.*[0].length);
    // ⌘4 turns snap off and on
    try f.ev(.{ .key = .{ .key = .digit4, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.pr.snap);
    try f.ev(.{ .key = .{ .key = .digit4, .mods = .{ .cmd = true } } });
    gpa.free(try f.frame(.{}));
    // right-click a note: the radial note menu, whose first action transposes the selection
    const c2 = f.centre(.{ .piano_note = m.n2 });
    try f.ev(.{ .pointer_down = .{ .x = c2[0], .y = c2[1], .button = .right } });
    try f.ev(.{ .pointer_up = .{ .x = c2[0], .y = c2[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.ctx.open and f.v.ctx.on_notes);
    // the colour chip cycles pitch → velocity
    @import("ctx_menu.zig").close(&f.v);
    gpa.free(try f.frame(.{}));
    try f.click(.{ .pr_act = .color }, .{});
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@import("note_btn.zig").ColorMode.velocity, f.v.pr.color_mode);
}

test "D93 responsive: a 400 × 300 piano roll folds the tools strip and lane; nothing overflows; 24 pt tool chips" {
    const gpa = testing.allocator;
    var m = try midiFixture(gpa);
    defer m.f.deinit();
    const f = &m.f;
    piano.open(&f.v, &f.p, m.clip);
    var L = f.v.layout();
    L.panel = .{ .x = 0, .y = 0, .w = 400, .h = 200 };
    var P = piano.parts(L);
    try testing.expectEqual(@as(f32, 0), P.tools.h);
    try testing.expectEqual(@as(f32, 0), P.vel.h);
    try testing.expect(P.grid.h > 100 and P.grid.x + P.grid.w <= 400);
    L.panel.h = 300;
    P = piano.parts(L);
    try testing.expectEqual(piano.tools_h, P.tools.h);
    try testing.expect(P.vel.h > 0 and P.vel.y + P.vel.h <= 300);
    // full size: tool chips are 24 pt high
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    const q = f.v.findNode(.{ .pr_act = .quantize }).?.rect;
    try testing.expect(q.h >= 24);
}

// ---------------------------------------------------------------- Live workflow gaps (docs/live-gaps.md)

test "live gaps: punch, tap and capture buttons in the transport bar; T taps" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const R = view.transportRects(f.v.layout());
    // left to right: record, capture, punch-in, loop, punch-out, position, tap, tempo, auto
    try testing.expect(R.capture.x >= R.record.x + R.record.w);
    try testing.expect(R.punch_in.x >= R.capture.x + R.capture.w and R.loop.x >= R.punch_in.x + R.punch_in.w);
    try testing.expect(R.punch_out.x >= R.loop.x + R.loop.w and R.position.x >= R.punch_out.x + R.punch_out.w);
    try testing.expect(R.tap.x >= R.position.x + R.position.w and R.tempo.x >= R.tap.x + R.tap.w);
    try testing.expect(R.auto.x >= R.tempo.x + R.tempo.w);
    const want = [_]struct { t: view.Target, tag: std.meta.Tag(T.Transport) }{
        .{ .t = .punch_in_toggle, .tag = .punch_in },
        .{ .t = .punch_out_toggle, .tag = .punch_out },
        .{ .t = .tap_tempo, .tag = .tap_tempo },
        .{ .t = .capture_midi, .tag = .capture_midi },
    };
    for (want) |w| {
        try f.click(w.t, .{});
        const reqs = try f.frame(.{});
        defer gpa.free(reqs);
        var saw = false;
        for (reqs) |r| if (r == .transport and r.transport == w.tag) {
            saw = true;
        };
        try testing.expect(saw);
    }
    // the punch switches show their state
    gpa.free(try f.frame(.{ .punch_in = true }));
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try f.v.writeTree(&buf.writer, &f.p, .{});
    try testing.expect(std.mem.indexOf(u8, buf.written(), "\"id\":\"transport.punch_in\",\"parent\":\"transport\",\"role\":\"toggle\"") != null);
    // T: one tap
    try f.ev(.{ .key = .{ .key = .t } });
    const reqs = try f.frame(.{});
    defer gpa.free(reqs);
    var taps: usize = 0;
    for (reqs) |r| if (r == .transport and r.transport == .tap_tempo) {
        taps += 1;
    };
    try testing.expectEqual(@as(usize, 1), taps);
}

test "live gaps: warp markers — double-click adds, drag stretches (snapped), double-click / Delete removes, two stay" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const clip = f.p.tracks.items[0].clips.items[1].id; // bar 3, 2 bars
    _ = try f.p.apply(gpa, .{ .set_clip_warp = .{ .clip = clip, .on = true, .mode = .complex_pro } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].warp_markers.items.len);
    const L = f.v.layout();
    const row = f.v.trackRow(L, 0);
    // double-click in the waveform, one bar into the clip (bar 4)
    const x = f.v.tickToX(L, 12 * tpq);
    const y = row.y + row.h * 0.7;
    try f.ev(.{ .pointer_down = .{ .x = x, .y = y } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .pointer_down = .{ .x = x, .y = y, .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = x, .y = y } });
    gpa.free(try f.frame(.{}));
    const ms = f.p.tracks.items[0].warp_markers.items;
    try testing.expectEqual(@as(usize, 3), ms.len);
    const added = ms[2];
    // content time: the clip starts 1 s into the media, so bar 4 is content beat 2 + 4 = 6
    try testing.expect(@abs(added.tick - 6 * tpq) <= tpq / 8);
    // nothing moved: the frame is where the old map put that tick (1 s + 2 s = 144 000)
    try testing.expect(@abs(added.frame - 144_000) <= 1500);
    try testing.expect(f.p.tracks.items[0].clips.items[1].start == 8 * tpq); // no clip move
    // drag its handle a beat right: one undo step, the source frame stays, the tick moves
    gpa.free(try f.frame(.{}));
    const h = f.centre(.{ .warp_marker = added.id });
    try f.ev(.{ .pointer_down = .{ .x = h[0], .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = h[0] + 10, .y = h[1] } });
    try f.ev(.{ .pointer_move = .{ .x = h[0] + f.v.ppq, .y = h[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h[0] + f.v.ppq, .y = h[1] } });
    gpa.free(try f.frame(.{}));
    var m = f.p.tracks.items[0].warp_markers.items[2];
    try testing.expectEqual(added.frame, m.frame);
    try testing.expect(@abs(m.tick - (added.tick + tpq)) <= tpq / 4); // snapped to the grid
    try testing.expectEqual(@as(i64, 0), @mod(m.tick + 8 * tpq - 4 * tpq, tpq / 4)); // on a grid line in song time
    // it cannot pass its neighbours (a drag far right stops before the end marker)
    gpa.free(try f.frame(.{}));
    const h2 = f.centre(.{ .warp_marker = m.id });
    try f.ev(.{ .pointer_down = .{ .x = h2[0], .y = h2[1] } });
    try f.ev(.{ .pointer_move = .{ .x = h2[0] + 4000, .y = h2[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h2[0] + 4000, .y = h2[1] } });
    gpa.free(try f.frame(.{}));
    m = f.p.tracks.items[0].warp_markers.items[2];
    try testing.expect(m.tick < f.p.tracks.items[0].warp_markers.items[1].tick);
    // selected (it was just dragged): Delete removes it
    try testing.expectEqual(@as(?core.Id, m.id), f.v.warp_sel);
    try f.ev(.{ .key = .{ .key = .delete } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].warp_markers.items.len);
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].clips.items.len); // the clip stays
    // double-click on a handle removes it, but never below two markers
    const first = f.p.tracks.items[0].warp_markers.items[0];
    _ = try f.p.apply(gpa, .{ .add_warp_marker = .{ .clip = clip, .frame = 100_000, .tick = 5 * tpq } });
    gpa.free(try f.frame(.{}));
    const third = f.p.tracks.items[0].warp_markers.items[2].id;
    const h3 = f.centre(.{ .warp_marker = third });
    try f.ev(.{ .pointer_down = .{ .x = h3[0], .y = h3[1] } });
    try f.ev(.{ .pointer_up = .{ .x = h3[0], .y = h3[1] } });
    gpa.free(try f.frame(.{}));
    try f.ev(.{ .pointer_down = .{ .x = h3[0], .y = h3[1], .clicks = 2 } });
    try f.ev(.{ .pointer_up = .{ .x = h3[0], .y = h3[1] } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].warp_markers.items.len);
    f.v.warp_sel = first.id;
    try f.ev(.{ .key = .{ .key = .delete } });
    gpa.free(try f.frame(.{}));
    try testing.expectEqual(@as(usize, 2), f.p.tracks.items[0].warp_markers.items.len);
}

test "D177 J3: the Collaborate popup offers the host \"Stop sharing\", a guest \"Leave\"" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    f.v.dialog = .collab;
    inline for (.{ false, true }) |guest| {
        const reqs = f.v.update(&f.p, .{}, .{ .sharing = true, .guest = guest });
        _ = reqs;
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try f.v.writeTree(&aw.writer, &f.p, .{});
        const at = std.mem.indexOf(u8, aw.written(), "\"dialog.share.stop\"") orelse return error.TestUnexpectedResult;
        const want = if (guest) "\"name\":\"Leave\"" else "\"name\":\"Stop sharing\"";
        try testing.expect(std.mem.indexOf(u8, aw.written()[at..][0..200], want) != null);
    }
}

test "D177 J4: a \"… first\" hint clears once the selection changes; posted again it shows; other messages stay" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 2);
    defer f.deinit();
    const t0 = f.p.tracks.items[0].id;
    gpa.free(try f.frame(.{ .message = "Select a track first", .message_seq = 1 }));
    try testing.expectEqualStrings("Select a track first", f.v.status.message);
    f.v.sel_track = t0; // the user selects a track
    gpa.free(try f.frame(.{ .message = "Select a track first", .message_seq = 1 }));
    try testing.expectEqualStrings("", f.v.status.message);
    gpa.free(try f.frame(.{ .message = "Select a track first", .message_seq = 1 }));
    try testing.expectEqualStrings("", f.v.status.message); // stays gone
    gpa.free(try f.frame(.{ .message = "Select a track first", .message_seq = 2 })); // asked again
    try testing.expectEqualStrings("Select a track first", f.v.status.message);
    gpa.free(try f.frame(.{ .message = "Saved Song.3daw", .message_seq = 3 }));
    f.v.sel_track = null;
    gpa.free(try f.frame(.{ .message = "Saved Song.3daw", .message_seq = 3 }));
    try testing.expectEqualStrings("Saved Song.3daw", f.v.status.message); // not a hint: stays
    try testing.expect(view.isHint("Open a MIDI clip first."));
    try testing.expect(!view.isHint("Saved"));
}

test "D177 J1: a kit track's clip opens in the piano roll folded to its pads, pad names on the keys, C1 in view" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    const tr = (try f.p.apply(gpa, .{ .add_track = .{ .name = Name.from("Kit"), .kind = .midi } })).created;
    _ = try f.p.apply(gpa, .{ .set_instrument = .{ .track = tr, .kind = .drums } });
    const ti = f.p.trackIndex(tr).?;
    _ = try f.p.apply(gpa, .{ .set_pad = .{ .pad = f.p.tracks.items[ti].pads.items[0].id, .name = Name.from("Kick") } });
    const clip = (try f.p.apply(gpa, .{ .add_midi_clip = .{ .track = tr, .start = 0, .length = 4 * tpq } })).created;
    gpa.free(try f.frame(.{}));
    try testing.expect(!f.v.pr.fold);
    piano.open(&f.v, &f.p, clip);
    gpa.free(try f.frame(.{}));
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.pr.fold);
    const pads = f.p.tracks.items[ti].pads.items;
    try testing.expectEqual(pads.len, @as(usize, f.v.pr.n_rows)); // one row per pad (an empty clip)
    var lo: u8 = 127;
    for (pads) |pd| lo = @min(lo, pd.note);
    try testing.expectEqual(@as(u8, 36), lo); // C1
    try testing.expectEqual(@as(u8, 36), f.v.pr.rows[f.v.pr.n_rows - 1]); // C1 is the bottom row
    try testing.expectEqualStrings("Kick", piano.padName(&f.p.tracks.items[ti], 36).?);
    // C1's row is on screen
    const L = f.v.layout();
    const P = piano.parts(L);
    const y = P.grid.y + @as(f32, @floatFromInt(f.v.pr.n_rows - 1)) * f.v.pr.key_h - f.v.pr.scroll_y;
    try testing.expect(y >= P.grid.y - 1 and y + f.v.pr.key_h <= P.grid.y + P.grid.h + 1);
}

test "D177 J2: the File menu: a top-bar list under its button with New, Open, Save, Save As, Save a Copy, Export Audio, Export .als and their shortcuts" {
    const gpa = testing.allocator;
    var f = try Fixture.init(gpa, 1);
    defer f.deinit();
    gpa.free(try f.frame(.{}));
    const b = f.v.findNode(.file_button) orelse return error.TestUnexpectedResult;
    try f.click(.file_button, .{});
    gpa.free(try f.frame(.{}));
    try testing.expect(f.v.ctx.open and f.v.ctx.panel == .file);
    try testing.expectEqual(@as(usize, 7), f.v.ctx.n);
    const want = [_][]const u8{ "New  \u{2318}N", "Open\u{2026}  \u{2318}O", "Save  \u{2318}S", "Save As\u{2026}  \u{21e7}\u{2318}S", "Save a Copy\u{2026}", "Export Audio\u{2026}  \u{21e7}\u{2318}R", "Export .als\u{2026}" };
    for (want, 0..) |w, k| try testing.expectEqualStrings(w, f.v.ctx.items[k].label[0..f.v.ctx.items[k].len]);
    try testing.expect(f.v.ctx.x >= b.rect.x - 0.5 and f.v.ctx.y >= b.rect.y + b.rect.h - 0.5); // under its button
    // Save a Copy → a file request; Export Audio → the D168 sheet
    @import("ctx_menu.zig").choose(&f.v, 4); // Save a Copy…
    var saw = false;
    for (f.v.requests.items) |r| saw = saw or (r == .file_action and r.file_action == .save_copy);
    try testing.expect(saw);
    @import("file_menu_ui.zig").act(&f.v, @intFromEnum(@import("file_menu_ui.zig").Act.export_audio));
    try testing.expectEqual(view.Dialog.render, f.v.dialog);
}
