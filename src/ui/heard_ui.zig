//! D192 step 3: clips drawn as they sound after the track's tools, with the original as an outline.
//!
//! The pictures come from the app in pieces of song time (`T.HeardProvider`); the window puts the
//! ones asked for on the GPU (`Lookup`). Where no tool acts, or a picture is not ready yet, the
//! clip's own waveform is drawn as always.
const std = @import("std");
const core = @import("core");
const draw = @import("draw.zig");
const tk = @import("tokens.zig");
const vw = @import("view.zig");

const View = vw.View;
const Rect = draw.Rect;

pub const Lookup = struct {
    ctx: *anyopaque,
    /// Song samples per piece.
    piece: i64,
    get: *const fn (ctx: *anyopaque, track: core.Id, k: u32) ?vw.MediaGpu,
};

/// `Instance.kind` flag of an audio body: only its outline (ui.wgsl).
pub const outline_flag: u32 = 1 << 10;

/// The original waveform of clip `c`, and how to draw it.
pub const Orig = struct { body: Rect, prm: [4]f32, col: tk.Rgba, kind: draw.Kind, framed: bool };

fn plain(v: *View, e: *draw.Emitter, c: *const core.Clip, o: *const Orig, x0: f32, x1: f32, clip: Rect) void {
    const r = clip.intersect(.{ .x = x0, .y = o.body.y, .w = x1 - x0, .h = o.body.h });
    if (r.w > 0) v.shapedAudio(e, o.body, o.prm, r, o.col, o.kind, v.tok.waveform_alpha, o.framed, c);
}

/// Draws the clip's body; `clip` = its visible part.
pub fn emit(v: *View, e: *draw.Emitter, L: vw.Layout, p: *const core.Project, tr: *const core.Track, c: *const core.Clip, o: Orig, clip: Rect) void {
    const look = v.heard orelse return plain(v, e, c, &o, o.body.x, o.body.x + o.body.w, clip);
    if (!v.rows.heard or c.lane != core.project.none or tr.freeze.media != 0 or !vw.rows.anyTool(tr) or clip.w <= 0 or clip.h <= 0)
        return plain(v, e, c, &o, o.body.x, o.body.x + o.body.w, clip);
    const len: f64 = @floatFromInt(look.piece);
    const s0 = core.time.tickToSample(c.start, p.tempo_bpm, p.sample_rate);
    const s1 = core.time.tickToSample(c.start + c.length, p.tempo_bpm, p.sample_rate);
    if (s1 <= s0) return;
    const per_px = (s1 - s0) / @as(f64, o.body.w);
    const a = @max(0, s0 + (clip.x - o.body.x) * per_px);
    const b = @min(s1, s0 + (clip.x + clip.w - o.body.x) * per_px);
    if (b <= a) return;
    _ = L;
    var k: u32 = @intFromFloat(@floor(a / len));
    const last: u32 = @intFromFloat(@floor(b / len));
    // neighbours without a picture are drawn in one go
    var from: ?f32 = null;
    var any = false;
    while (k <= last) : (k += 1) {
        const p0 = @max(s0, @as(f64, @floatFromInt(k)) * len);
        const p1 = @min(s1, @as(f64, @floatFromInt(k + 1)) * len);
        const x0 = o.body.x + @as(f32, @floatCast((p0 - s0) / per_px));
        const x1 = o.body.x + @as(f32, @floatCast((p1 - s0) / per_px));
        const mg = look.get(look.ctx, tr.id, k) orelse {
            if (from == null) from = x0;
            continue;
        };
        if (from) |f| plain(v, e, c, &o, f, x0, clip);
        from = null;
        // the level with about one slice per pixel, as for the clip's own waveform
        var lv: u32 = 0;
        var slice: f64 = @floatFromInt(mg.hop);
        while (lv + 1 < mg.levels and slice * 2 <= per_px / @max(1, e.s)) : (lv += 1) slice *= 2;
        const base = @as(f64, @floatFromInt(k)) * len;
        const prm = [4]f32{ @floatCast((p0 - base) / slice), @floatCast((p1 - base) / slice), @floatFromInt(mg.base[lv]), @floatFromInt(mg.len[lv]) };
        const r = Rect{ .x = x0, .y = o.body.y, .w = x1 - x0, .h = o.body.h };
        const cl = clip.intersect(r);
        if (cl.w <= 0) continue;
        if (o.framed) vw.console.audio(v, e, r, prm, cl, o.col, o.kind, v.tok.waveform_alpha) else e.audio(r, prm, cl, o.col, o.kind, v.tok.waveform_alpha);
        any = true;
    }
    if (from) |f| plain(v, e, c, &o, f, o.body.x + o.body.w, clip);
    // the original as an outline, over the whole clip (a spectrogram shows pitch: no outline)
    if (!any or o.kind == .audio_spectrogram) return;
    const before = e.n;
    v.shapedAudio(e, o.body, o.prm, clip, v.tok.text_primary, .audio_clip, 0.55, false, c);
    for (e.out[before..e.n]) |*in| in.kind |= outline_flag;
}
