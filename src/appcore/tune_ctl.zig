//! Tune (D82, D87) on the app side: clip analysis for the graph editor and per-singer voicing
//! calibration. Runs on the UI/control thread (offline analysis of the clip media; never the
//! audio thread):
//!   - `analyse`: SwiftF0 over each clip of the device's track (or one clip) → pitch curve
//!     (cached for the editor) and the segmenter's notes → `clear_tune_notes` + `add_tune_note`
//!     commands in one undo group (so collaborators see the same notes, D14).
//!   - `learn`: `dsp.calib.learn` over the track's clips → the curve into the device's hidden
//!     params (one undo group), so it is saved with the project and synced in collab (D87).
//!   - `curve`: the cached pitch curve of a clip (the editor's data, and MCP `tune_curve`).
const std = @import("std");
const core = @import("core");
const dsp = @import("dsp");
const ui = @import("ui");
const io_mod = @import("io");

const P = core.project;
const T = ui.types;

const Key = struct { dev: core.Id, clip: core.Id };

/// One clip's analysis: SwiftF0 frames at media frames (centre = source frame).
const Curve = struct { pts: []T.TunePt, media_rate: f64 };

pub const TuneCtl = struct {
    gpa: std.mem.Allocator,
    cache: std.AutoHashMapUnmanaged(Key, Curve) = .empty,

    pub fn deinit(c: *TuneCtl) void {
        var it = c.cache.valueIterator();
        while (it.next()) |v| c.gpa.free(v.pts);
        c.cache.deinit(c.gpa);
    }

    pub fn provider(c: *TuneCtl) T.TuneProvider {
        return .{ .ctx = c, .curve = curveCb };
    }

    fn curveCb(ctx: *anyopaque, dev: core.Id, clip: core.Id) ?[]const T.TunePt {
        const c: *TuneCtl = @ptrCast(@alignCast(ctx));
        const e = c.cache.get(.{ .dev = dev, .clip = clip }) orelse return null;
        return e.pts;
    }

    pub fn curve(c: *TuneCtl, dev: core.Id, clip: core.Id) ?[]const T.TunePt {
        return curveCb(c, dev, clip);
    }

    fn put(c: *TuneCtl, k: Key, pts: []T.TunePt, rate: f64) !void {
        if (c.cache.fetchRemove(k)) |old| c.gpa.free(old.value.pts);
        try c.cache.put(c.gpa, k, .{ .pts = pts, .media_rate = rate });
    }
};

/// Mono mix of a clip's used span of media (source frames [offset, offset + len)). Caller frees.
fn clipAudio(gpa: std.mem.Allocator, p: *const P.Project, store: *const io_mod.MediaStore, c: *const P.Clip) !?struct { x: []f32, rate: f64, first: i64 } {
    const b = store.get(c.media) orelse return null;
    if (b.channels.len == 0) return null;
    const rate = b.sample_rate;
    const secs = core.time.tickToSample(c.length, p.tempo_bpm, rate);
    const first: usize = @intCast(@min(c.offset, b.frames()));
    const n = @min(b.frames() - first, @as(usize, @intFromFloat(@max(0, secs))));
    if (n == 0) return null;
    const x = try gpa.alloc(f32, n);
    @memset(x, 0);
    const g = 1 / @as(f32, @floatFromInt(b.channels.len));
    for (b.channels) |ch| for (x, ch[first .. first + n]) |*o, v| {
        o.* += v * g;
    };
    return .{ .x = x, .rate = rate, .first = @intCast(first) };
}

fn deviceTrack(p: *const P.Project, dev: core.Id) !*const P.Track {
    const loc = p.findDevice(dev) orelse return error.NotFound;
    const t = &p.tracks.items[loc.track];
    if (t.devices.items[loc.device].kind != .tune) return error.BadValue;
    return t;
}

pub const AnalyseResult = struct { clips: u32 = 0, notes: u32 = 0 };

/// Analyse the device's clips (or one): cache the pitch curve and replace that clip's notes.
/// `apply` applies one command in undo group `group` (the shell's applyGrouped).
pub fn analyse(c: *TuneCtl, p: *const P.Project, store: *const io_mod.MediaStore, dev: core.Id, only: core.Id, ctx: anytype) !AnalyseResult {
    const t = try deviceTrack(p, dev);
    var res: AnalyseResult = .{};
    // collect first: applying commands moves the project's arrays
    var clips: std.ArrayList(P.Clip) = .empty;
    defer clips.deinit(c.gpa);
    for (t.clips.items) |cl| if ((only == P.none or cl.id == only) and cl.lane == P.none) try clips.append(c.gpa, cl);
    if (only != P.none and clips.items.len == 0) return error.NotFound;
    for (clips.items) |cl| {
        const au = (try clipAudio(c.gpa, p, store, &cl)) orelse continue;
        defer c.gpa.free(au.x);
        const fr = try dsp.swiftf0.analyse(c.gpa, au.x, au.rate);
        defer c.gpa.free(fr);
        const pts = try c.gpa.alloc(T.TunePt, fr.len);
        for (fr, pts) |f, *o| o.* = .{ .frame = f.center + au.first, .midi = if (f.f0 > 0) @floatCast(69 + 12 * @log2(@as(f64, f.f0) / 440)) else 0, .conf = f.conf };
        try c.put(.{ .dev = dev, .clip = cl.id }, pts, au.rate);
        const notes = try dsp.segment.segment(c.gpa, fr, au.rate, .{});
        defer c.gpa.free(notes);
        _ = try ctx.apply(.{ .clear_tune_notes = .{ .device = dev, .clip = cl.id } });
        for (notes) |n| {
            _ = try ctx.apply(.{ .add_tune_note = .{
                .device = dev,
                .clip = cl.id,
                .start = n.start + au.first,
                .end = n.end + au.first,
                .centre = std.math.clamp(n.centre, 0, 127),
            } });
            res.notes += 1;
        }
        res.clips += 1;
    }
    return res;
}

/// Learn the singer's voicing curve from the device's clips (D87). Returns the curve, or null
/// when the material has too little voiced / unvoiced audio to learn from.
pub fn learn(c: *TuneCtl, p: *const P.Project, store: *const io_mod.MediaStore, dev: core.Id, ctx: anytype) !?dsp.calib.Curve {
    const t = try deviceTrack(p, dev);
    // all clips back to back at the first clip's rate (≤ 3 minutes)
    var all: std.ArrayList(f32) = .empty;
    defer all.deinit(c.gpa);
    var rate: f64 = 0;
    for (t.clips.items) |cl| {
        if (cl.lane != P.none) continue;
        const au = (try clipAudio(c.gpa, p, store, &cl)) orelse continue;
        defer c.gpa.free(au.x);
        if (rate == 0) rate = au.rate;
        if (au.rate != rate) continue;
        try all.appendSlice(c.gpa, au.x);
        if (@as(f64, @floatFromInt(all.items.len)) > 180 * rate) break;
    }
    if (rate == 0) return null;
    const curve = (try dsp.calib.learn(c.gpa, all.items, rate)) orelse return null;
    const F = core.fx.tune;
    for (curve, 0..) |v, i| _ = try ctx.apply(.{ .set_fx_param = .{ .device = dev, .param = @intCast(F.cal0 + i), .value = v } });
    _ = try ctx.apply(.{ .set_fx_param = .{ .device = dev, .param = F.cal_learned, .value = 1 } });
    return curve;
}

/// Back to the default curve.
pub fn forget(dev: core.Id, ctx: anytype) !void {
    const F = core.fx.tune;
    for (core.fx.tune_cal_default, 0..) |v, i| _ = try ctx.apply(.{ .set_fx_param = .{ .device = dev, .param = @intCast(F.cal0 + i), .value = v } });
    _ = try ctx.apply(.{ .set_fx_param = .{ .device = dev, .param = F.cal_learned, .value = 0 } });
}
