//! D154 / draft H.52 (and A4): the track header's volume and pan fields take a typed value, as
//! Live's number boxes do. A click without a drag, or a double-click, starts typing; Return (or
//! Tab) sets the value, Esc cancels, a click elsewhere cancels; Delete (or Backspace) with
//! nothing typed puts the control back to its default (0 dB, centre). Volume: dB ("-6", "+2.5",
//! clamped to the fader's range). Pan: "C" / "0", "25L" / "25R", or -50..50 (negative = left).
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const vw = @import("view.zig");

const View = vw.View;
const Id = core.Id;

pub const What = enum { gain, pan };

pub const State = struct {
    track: Id,
    what: What,
    buf: [16]u8 = undefined,
    len: u8 = 0,
};

pub fn begin(v: *View, track: Id, what: What) void {
    v.num_edit = .{ .track = track, .what = what };
}

pub fn editing(v: *const View) bool {
    return v.num_edit != null;
}

pub fn cancel(v: *View) void {
    v.num_edit = null;
}

/// Keys while typing. Always consumes them.
pub fn key(v: *View, k: T.Key) void {
    const ne = &(v.num_edit orelse return);
    _ = ne;
    const e = &v.num_edit.?;
    switch (k) {
        .escape => v.num_edit = null,
        .enter, .tab => commit(v),
        .backspace, .delete => {
            if (e.len == 0) { // Live: Delete puts a control back to its default
                const tid = e.track;
                const w = e.what;
                v.num_edit = null;
                v.edit(if (w == .gain) .{ .set_track_gain = .{ .track = tid, .db = 0 } } else .{ .set_track_pan = .{ .track = tid, .pan = 0 } }, 0);
            } else e.len -= 1;
        },
        else => {},
    }
}

pub fn text(v: *View, s: []const u8) void {
    if (v.num_edit == null) return;
    const e = &v.num_edit.?;
    for (s) |ch0| {
        const ch = std.ascii.toUpper(ch0);
        const ok = (ch >= '0' and ch <= '9') or ch == '.' or ch == ',' or ch == '-' or ch == '+' or (e.what == .pan and (ch == 'L' or ch == 'R' or ch == 'C'));
        if (!ok or e.len >= e.buf.len) continue;
        e.buf[e.len] = if (ch == ',') '.' else ch;
        e.len += 1;
    }
}

pub fn parseGain(s: []const u8) ?f32 {
    const txt = std.mem.trim(u8, s, " ");
    if (txt.len == 0) return null;
    const x = std.fmt.parseFloat(f32, if (txt[0] == '+') txt[1..] else txt) catch return null;
    if (std.math.isNan(x)) return null;
    return std.math.clamp(x, vw.gain_min, vw.gain_max);
}

/// Pan as typed → -1..1 ("C", "25L", "25R", "-25", "25").
pub fn parsePan(s: []const u8) ?f32 {
    const txt = std.mem.trim(u8, s, " ");
    if (txt.len == 0) return null;
    if (std.mem.eql(u8, txt, "C")) return 0;
    const last = txt[txt.len - 1];
    const sign: f32 = if (last == 'L') -1 else 1;
    const num = if (last == 'L' or last == 'R') txt[0 .. txt.len - 1] else txt;
    if (num.len == 0) return null;
    const x = std.fmt.parseFloat(f32, if (num[0] == '+') num[1..] else num) catch return null;
    if (std.math.isNan(x)) return null;
    return std.math.clamp(sign * x / 50, -1, 1);
}

fn commit(v: *View) void {
    const e = v.num_edit orelse return;
    v.num_edit = null;
    const txt = e.buf[0..e.len];
    switch (e.what) {
        .gain => if (parseGain(txt)) |db| v.edit(.{ .set_track_gain = .{ .track = e.track, .db = @round(db * 10) / 10 } }, 0),
        .pan => if (parsePan(txt)) |pn| v.edit(.{ .set_track_pan = .{ .track = e.track, .pan = @round(pn * 100) / 100 } }, 0),
    }
}

/// The field's text while it is being typed into (null: show the value).
pub fn label(v: *const View, track: Id, what: What, buf: []u8) ?[]const u8 {
    const e = v.num_edit orelse return null;
    if (e.track != track or e.what != what) return null;
    return std.fmt.bufPrint(buf, "{s}\u{2502}", .{e.buf[0..e.len]}) catch null;
}

test "typed volume and pan values" {
    try std.testing.expectEqual(@as(?f32, -6), parseGain("-6"));
    try std.testing.expectEqual(@as(?f32, 2.5), parseGain("+2.5"));
    try std.testing.expectEqual(@as(?f32, vw.gain_max), parseGain("99"));
    try std.testing.expect(parseGain("") == null);
    try std.testing.expectEqual(@as(?f32, 0), parsePan("C"));
    try std.testing.expectEqual(@as(?f32, -0.5), parsePan("25L"));
    try std.testing.expectEqual(@as(?f32, 1), parsePan("50R"));
    try std.testing.expectEqual(@as(?f32, -0.2), parsePan("-10"));
    try std.testing.expect(parsePan("L") == null);
}
