//! The take being recorded, drawn as it arrives: a clip that grows from where the take will land
//! to the playhead, with its waveform (peak, and RMS darker inside) from `Status.rec_live`,
//! one bar per pixel column. Replaced by the real clip when the take is finished.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const vw = @import("view.zig");

const View = vw.View;
const Layout = vw.Layout;
const Rect = draw.Rect;

pub fn emitTrack(v: *View, e: *draw.Emitter, L: Layout, tr: *const core.Track, i: usize) void {
    for (v.status.rec_live) |*rl| if (rl.track == tr.id) emit(v, e, L, rl, i);
}

fn emit(v: *View, e: *draw.Emitter, L: Layout, rl: *const T.RecLive, i: usize) void {
    if (rl.peak.len == 0) return;
    const t = &v.tok;
    const lc = L.lanes;
    const row = v.trackRow(L, i);
    const filled = rl.start + @as(core.Tick, @intFromFloat(@as(f64, @floatFromInt(rl.peak.len)) * rl.block_ticks));
    // the clip reaches the playhead while recording; the last round-trip latency (what is still
    // on its way through the converters) fills in as it arrives
    const end = if (v.status.recording) @max(filled, v.status.playhead) else filled;
    const x0 = v.tickToX(L, rl.start);
    const x1 = v.tickToX(L, end);
    const xw = v.tickToX(L, filled); // waveform up to here
    const r = Rect{ .x = x0, .y = row.y + 1, .w = @max(1, x1 - x0), .h = row.h - 2 };
    if (r.x > lc.x + lc.w or r.x + r.w < lc.x) return;
    const strip_h: f32 = 13;
    const rec = t.state_record;
    e.rect(r, tk.mix(rec, t.waveform_body, 0.8), t.radius_sm, lc);
    e.rect(.{ .x = r.x, .y = r.y, .w = r.w, .h = strip_h }, rec, t.radius_sm, lc);
    e.text(.xs_medium, "Recording", @max(r.x, lc.x) + 4, r.y + 10, @import("theme.zig").titleInk(rec), r.intersect(lc));
    const body = Rect{ .x = r.x, .y = r.y + strip_h + 1, .w = r.w, .h = r.h - strip_h - 2 };
    if (body.h < 4) return;
    const mid = body.y + body.h / 2;
    const half = body.h / 2;
    // one bar per pixel column, visible part only
    const px = 1 / v.scale;
    const vis0 = @max(body.x, lc.x);
    const ww = @max(px, xw - x0);
    const vis1 = @min(@min(body.x + ww, body.x + body.w), lc.x + lc.w);
    const per_col = @as(f64, @floatFromInt(rl.peak.len)) / @as(f64, ww);
    var x = vis0;
    while (x < vis1) : (x += px) {
        const b0: usize = @intFromFloat(@max(0, @floor((x - body.x) / ww * @as(f32, @floatFromInt(rl.peak.len)))));
        const b1: usize = @min(rl.peak.len, b0 + @max(1, @as(usize, @intFromFloat(@ceil(per_col * px)))));
        if (b0 >= rl.peak.len) break;
        var pk: f32 = 0;
        var rm: f32 = 0;
        for (rl.peak[b0..b1], rl.rms[b0..b1]) |a, b| {
            pk = @max(pk, a);
            rm = @max(rm, b);
        }
        const hp = @min(1, pk) * half;
        const hr = @min(1, rm) * half;
        if (hp > 0) e.rect(.{ .x = x, .y = mid - hp, .w = px, .h = 2 * hp }, tk.withAlpha(t.text_primary, 150), 0, body);
        if (hr > 0) e.rect(.{ .x = x, .y = mid - hr, .w = px, .h = 2 * hr }, t.text_primary, 0, body);
    }
}
