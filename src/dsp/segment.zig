//! Segmenter (A28, D82 graph path): pitch frames → notes ("blobs") for Tune's graph editor.
//!
//! Input: SwiftF0 frames of a clip (`swiftf0.analyse`, full look-ahead). Output: notes with a
//! start/end (input samples), the note's pitch centre (median MIDI over its middle, so scoops and
//! releases do not pull it) and the nearest semitone. Rules, in order:
//!   1. voiced runs (confidence ≥ `voiced`) split notes; gaps shorter than `bridge_s` inside a
//!      legato line are bridged when the pitch on both sides agrees within `same_st`;
//!   2. inside a run, a note ends where the pitch leaves the running note centre by more than
//!      `jump_st` and stays away for `hold_s` (vibrato and scoops stay inside one note);
//!   3. notes shorter than `min_s` merge into the neighbour with the closer centre.
//! Offline only (worker thread); allocates.
const std = @import("std");
const swiftf0 = @import("swiftf0.zig");

pub const Note = struct {
    start: i64,
    end: i64,
    /// Median pitch of the note's middle 60 %, MIDI (float).
    centre: f32,
    /// Nearest semitone of `centre`.
    semitone: i16,
};

pub const Opts = struct {
    voiced: f32 = 0.5,
    jump_st: f32 = 0.6,
    hold_s: f64 = 0.03,
    min_s: f64 = 0.07,
    bridge_s: f64 = 0.06,
    same_st: f32 = 0.5,
    /// Window of the centred moving average used for jump detection (light: vibrato fragments are
    /// merged back by pitch afterwards).
    smooth_s: f64 = 0.03,
    /// Longest piece that can be a vibrato swing (half a cycle at ~4 Hz).
    swing_s: f64 = 0.13,
};

fn midiOf(hz: f32) f32 {
    return 69 + 12 * std.math.log2(hz / 440);
}

/// Median of `xs` (sorts a scratch copy).
fn median(gpa: std.mem.Allocator, xs: []const f32) !f32 {
    const t = try gpa.dupe(f32, xs);
    defer gpa.free(t);
    std.mem.sort(f32, t, {}, std.sort.asc(f32));
    return t[t.len / 2];
}

pub fn segment(gpa: std.mem.Allocator, frames: []const swiftf0.Frame, fs: f64, o: Opts) ![]Note {
    var out: std.ArrayList(Note) = .empty;
    errdefer out.deinit(gpa);
    if (frames.len == 0) return out.toOwnedSlice(gpa);
    const hop_s = if (frames.len > 1) @as(f64, @floatFromInt(frames[1].center - frames[0].center)) / fs else 0.016;
    const hold: usize = @max(1, @as(usize, @intFromFloat(@round(o.hold_s / hop_s))));
    const half: i64 = @intFromFloat(@round(hop_s * fs / 2));
    // pitch smoothed over one vibrato cycle (centred: offline), within voiced runs
    const sm = try gpa.alloc(f32, frames.len);
    defer gpa.free(sm);
    const w: usize = @max(1, @as(usize, @intFromFloat(@round(o.smooth_s / 2 / hop_s))));
    for (frames, 0..) |f, q| {
        if (f.conf < o.voiced) {
            sm[q] = 0;
            continue;
        }
        var acc: f32 = 0;
        var n: f32 = 0;
        var a = q;
        while (a > 0 and q - a < w and frames[a - 1].conf >= o.voiced) a -= 1;
        var b = q;
        while (b + 1 < frames.len and b - q < w and frames[b + 1].conf >= o.voiced) b += 1;
        for (frames[a .. b + 1]) |g| {
            acc += midiOf(g.f0);
            n += 1;
        }
        sm[q] = acc / n;
    }
    // 1. note boundaries as frame index ranges
    const Rng = struct { a: usize, b: usize }; // [a, b)
    var rs: std.ArrayList(Rng) = .empty;
    defer rs.deinit(gpa);
    var i: usize = 0;
    while (i < frames.len) {
        if (frames[i].conf < o.voiced) {
            i += 1;
            continue;
        }
        var j = i;
        var start = i;
        var centre = sm[i];
        var n_in: f32 = 1;
        var away: usize = 0;
        while (j + 1 < frames.len and frames[j + 1].conf >= o.voiced) {
            j += 1;
            const m = sm[j];
            if (@abs(m - centre) > o.jump_st) {
                away += 1;
                if (away >= hold) {
                    // the note ended where it first left
                    const cut = j + 1 - away;
                    try rs.append(gpa, .{ .a = start, .b = cut });
                    start = cut;
                    centre = sm[cut];
                    n_in = 1;
                    var k = cut + 1;
                    while (k <= j) : (k += 1) {
                        centre += (sm[k] - centre) / (n_in + 1);
                        n_in += 1;
                    }
                    away = 0;
                }
            } else {
                away = 0;
                // running centre, slow (scoops at the start barely move it)
                n_in = @min(n_in + 1, 12);
                centre += (m - centre) / n_in;
            }
        }
        try rs.append(gpa, .{ .a = start, .b = j + 1 });
        i = j + 1;
    }
    // centres
    var cs: std.ArrayList(f32) = .empty;
    defer cs.deinit(gpa);
    var buf: std.ArrayList(f32) = .empty;
    defer buf.deinit(gpa);
    for (rs.items) |r| {
        buf.clearRetainingCapacity();
        const n = r.b - r.a;
        const lo = r.a + n / 5;
        const hi = @max(lo + 1, r.b - n / 5);
        for (frames[lo..hi]) |f| try buf.append(gpa, midiOf(f.f0));
        try cs.append(gpa, try median(gpa, buf.items));
    }
    // 2. bridge short unvoiced gaps between notes of the same pitch
    var k: usize = 0;
    while (k + 1 < rs.items.len) {
        const gap = @as(f64, @floatFromInt(frames[rs.items[k + 1].a].center - frames[rs.items[k].b - 1].center)) / fs - hop_s;
        if (gap > 0 and gap <= o.bridge_s and @abs(cs.items[k] - cs.items[k + 1]) <= o.same_st) {
            rs.items[k].b = rs.items[k + 1].b;
            _ = rs.orderedRemove(k + 1);
            _ = cs.orderedRemove(k + 1);
        } else k += 1;
    }
    // 2b. touching neighbours at the same pitch (vibrato swings cut at the jump threshold) merge
    k = 0;
    while (k + 1 < rs.items.len) {
        if (rs.items[k].b == rs.items[k + 1].a and @abs(cs.items[k] - cs.items[k + 1]) <= o.same_st) {
            const wa: f32 = @floatFromInt(rs.items[k].b - rs.items[k].a);
            const wb: f32 = @floatFromInt(rs.items[k + 1].b - rs.items[k + 1].a);
            cs.items[k] = (cs.items[k] * wa + cs.items[k + 1] * wb) / (wa + wb);
            rs.items[k].b = rs.items[k + 1].b;
            _ = rs.orderedRemove(k + 1);
            _ = cs.orderedRemove(k + 1);
        } else k += 1;
    }
    // 2c. vibrato swings: a short piece (< `swing_s`) between two touching pieces that agree
    // within `same_st` belongs to them (all three merge). A fast trill (a–b–a) merges too.
    const swing: usize = @max(1, @as(usize, @intFromFloat(@round(o.swing_s / hop_s))));
    var changed = true;
    while (changed) {
        changed = false;
        k = 1;
        while (k + 1 < rs.items.len) : (k += 1) {
            const r = rs.items[k];
            if (r.b - r.a >= swing) continue;
            if (rs.items[k - 1].b != r.a or rs.items[k + 1].a != r.b) continue;
            if (@abs(cs.items[k - 1] - cs.items[k + 1]) > o.same_st) continue;
            var wsum: f32 = 0;
            var acc: f32 = 0;
            for (k - 1..k + 2) |q| {
                const ww: f32 = @floatFromInt(rs.items[q].b - rs.items[q].a);
                acc += cs.items[q] * ww;
                wsum += ww;
            }
            cs.items[k - 1] = acc / wsum;
            rs.items[k - 1].b = rs.items[k + 1].b;
            _ = rs.orderedRemove(k);
            _ = cs.orderedRemove(k);
            _ = rs.orderedRemove(k);
            _ = cs.orderedRemove(k);
            changed = true;
            break;
        }
    }
    // 3. merge notes shorter than min_s into the closer neighbour
    const min_frames: usize = @max(1, @as(usize, @intFromFloat(@round(o.min_s / hop_s))));
    k = 0;
    while (k < rs.items.len and rs.items.len > 1) {
        const r = rs.items[k];
        if (r.b - r.a >= min_frames) {
            k += 1;
            continue;
        }
        const has_l = k > 0 and rs.items[k - 1].b == r.a;
        const has_r = k + 1 < rs.items.len and rs.items[k + 1].a == r.b;
        if (!has_l and !has_r) {
            _ = rs.orderedRemove(k);
            _ = cs.orderedRemove(k);
            continue;
        }
        const left = has_l and (!has_r or @abs(cs.items[k - 1] - cs.items[k]) <= @abs(cs.items[k + 1] - cs.items[k]));
        if (left) {
            rs.items[k - 1].b = r.b;
        } else {
            rs.items[k + 1].a = r.a;
        }
        _ = rs.orderedRemove(k);
        _ = cs.orderedRemove(k);
    }
    for (rs.items, cs.items) |r, c| try out.append(gpa, .{
        .start = frames[r.a].center - half,
        .end = frames[r.b - 1].center + half,
        .centre = c,
        .semitone = @intFromFloat(@round(c)),
    });
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const singer = @import("tune_singer.zig");

test "segment: the synthetic singer's notes come back with the right pitches and boundaries" {
    swiftf0.ensure();
    const s = try singer.synth(&singer.phrase, .{ .seed = 11 });
    const fr = try swiftf0.analyse(testing.allocator, s.x, singer.FS);
    defer testing.allocator.free(fr);
    const notes = try segment(testing.allocator, fr, singer.FS, .{});
    defer testing.allocator.free(notes);
    // truth: the intended notes, as runs of `s.note` over voiced samples
    var truth: std.ArrayList(Note) = .empty;
    defer truth.deinit(testing.allocator);
    var i: usize = 0;
    while (i < s.x.len) : (i += 1) {
        if (s.f0[i] <= 0) continue;
        const n = s.note[i];
        var j = i;
        while (j + 1 < s.x.len and s.note[j + 1] == n and s.f0[j + 1] > 0) j += 1;
        if (j - i > 2400) try truth.append(testing.allocator, .{ .start = @intCast(i), .end = @intCast(j), .centre = n, .semitone = @intFromFloat(n) });
        i = j;
    }
    // every true note is covered by one detected note with the same semitone (± detune: the
    // singer is up to 30 c off, so the nearest semitone can differ only past ±50 c)
    var hit: usize = 0;
    var bound_err: f64 = 0;
    for (truth.items) |t| {
        const mid = @divTrunc(t.start + t.end, 2);
        for (notes) |n| if (n.start <= mid and mid < n.end) {
            if (n.semitone == t.semitone) hit += 1;
            bound_err += @abs(@as(f64, @floatFromInt(n.start - t.start))) / singer.FS;
            break;
        };
    }
    try testing.expect(truth.items.len >= 10);
    try testing.expect(hit >= truth.items.len - 1);
    try testing.expect(bound_err / @as(f64, @floatFromInt(truth.items.len)) < 0.06);
    try testing.expect(notes.len <= truth.items.len + 3);
}
