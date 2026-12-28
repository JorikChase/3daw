//! D192: what a tool's curve value means in real units ("1.50 beats back", "-4.3 dB", "+7 st"),
//! and back from typed text to a curve value. The formulas are the ones of `dsp/shaper.zig`
//! (header comment there); the UI module does not link the DSP.
const std = @import("std");
const core = @import("core");
const P = core.project;

pub const Ctx = struct {
    kind: P.ShapeTarget,
    depth: f64 = 1,
    p: [P.module_params]f32 = @splat(0),
    /// One pass of the curve, ticks.
    loop: f64 = @floatFromInt(core.time.ticks_per_quarter),
    bpm: f64 = 120,
};

const tpq: f64 = @floatFromInt(core.time.ticks_per_quarter);

/// Time module: a fixed range in ms instead of the cycle (0 = none).
fn fineMs(c: Ctx) f64 {
    return switch (@as(u8, @intFromFloat(std.math.clamp(@round(c.p[0]), 0, 4)))) {
        1 => 2.5,
        2 => 10,
        3 => 20,
        else => 0,
    };
}
fn lookBack(c: Ctx) bool {
    return @round(c.p[0]) == P.time_look_back;
}

/// The real value at curve value `y`, curve position `x` (both 0..1).
pub fn real(c: Ctx, y_in: f64, x: f64) f64 {
    const y = std.math.clamp(y_in, 0, 1);
    const d = c.depth;
    return switch (c.kind) {
        .volume => 20 * @log10(@max(0, 1 - d * (1 - y))), // dB, -inf at silence
        .pan => 50 * d * (2 * y - 1), // -50 left .. 50 right
        .filter_cutoff => 20 * std.math.pow(f64, 1000, 1 - d * (1 - y)), // Hz
        .time => if (fineMs(c) > 0) d * (1 - y) * fineMs(c) else if (lookBack(c)) d * (1 - y) * c.loop / tpq else d * (x - @min(y, x)) * c.loop / tpq,
        .width => blk: { // %
            const t = if (y <= 0.5) 2 * y else 1 + (2 * y - 1) * (c.p[0] - 1);
            break :blk 100 * (1 + d * (t - 1));
        },
        .drive => d * y * c.p[0], // dB
        .crush, .noise => 100 * d * y, // %
        .liquid => 100 * (0.5 + d * (y - 0.5)), // %
        .pitch => blk: { // semitones
            const st = d * c.p[0] * (2 * y - 1);
            break :blk if (c.p[1] >= 0.5) @round(st) else st;
        },
    };
}

pub fn text(c: Ctx, y: f64, x: f64, buf: []u8) []const u8 {
    const v = real(c, y, x);
    const F = std.fmt.bufPrint;
    return (switch (c.kind) {
        .volume => if (v < -90) F(buf, "-inf dB", .{}) else F(buf, "{s}{d:.1} dB", .{ if (v > 0.05) "+" else "", if (@abs(v) < 0.05) 0 else v }),
        .pan => if (@abs(v) < 0.5) F(buf, "Centre", .{}) else F(buf, "{d:.0}{s}", .{ @abs(v), if (v < 0) "L" else "R" }),
        .filter_cutoff => if (v >= 999.5) F(buf, "{d:.2} kHz", .{v / 1000}) else F(buf, "{d:.0} Hz", .{v}),
        .time => if (fineMs(c) > 0) F(buf, "{d:.1} ms back", .{v}) else if (v < 0.005) F(buf, "Now", .{}) else F(buf, "{d:.2} beat{s} back", .{ v, if (@abs(v - 1) < 0.005) "" else "s" }),
        .width, .crush, .noise, .liquid => F(buf, "{d:.0} %", .{v}),
        .drive => F(buf, "+{d:.1} dB", .{v}),
        .pitch => if (@abs(v - @round(v)) < 0.005) F(buf, "{s}{d:.0} st", .{ if (v > 0.5) "+" else "", if (@abs(v) < 0.5) 0 else v }) else F(buf, "{s}{d:.2} st", .{ if (v > 0) "+" else "", v }),
    }) catch "";
}

/// A typed value → curve value 0..1 at position `x` (clamped to what the tool can do); null when
/// it is not a number. Units may be left out; "k" = kHz, "L" / "R" / "C" for pan, "-inf".
pub fn parse(c: Ctx, s_in: []const u8, x: f64) ?f32 {
    var low: [24]u8 = undefined;
    const trimmed = std.mem.trim(u8, s_in, " ");
    if (trimmed.len == 0 or trimmed.len > low.len) return null;
    const s = std.ascii.lowerString(&low, trimmed);
    if (c.kind == .volume and std.mem.startsWith(u8, s, "-inf")) return clampY(1 - 1 / @max(1e-6, c.depth));
    if (c.kind == .pan and s[0] == 'c') return 0.5;
    if (c.kind == .time and std.mem.startsWith(u8, s, "now")) return if (fineMs(c) > 0 or lookBack(c)) 1 else clampY(x);
    var n: usize = 0;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.' or s[n] == '-' or s[n] == '+')) n += 1;
    const num = std.fmt.parseFloat(f64, if (s[0] == '+') s[1..n] else s[0..n]) catch return null;
    if (!std.math.isFinite(num)) return null;
    const unit = std.mem.trim(u8, s[n..], " ");
    const d = @max(1e-6, c.depth);
    return clampY(switch (c.kind) {
        .volume => 1 - (1 - std.math.pow(f64, 10, num / 20)) / d,
        .pan => ((if (unit.len > 0 and unit[0] == 'l') -@abs(num) else num) / 50 / d + 1) / 2,
        .filter_cutoff => 1 - (1 - @log(@max(1, num * @as(f64, if (unit.len > 0 and unit[0] == 'k') 1000 else 1)) / 20) / @log(@as(f64, 1000))) / d,
        .time => if (fineMs(c) > 0) 1 - num / (fineMs(c) * d) else if (lookBack(c)) 1 - num * tpq / (c.loop * d) else x - num * tpq / (c.loop * d),
        .width => blk: {
            const t = 1 + (num / 100 - 1) / d;
            break :blk if (t <= 1) t / 2 else if (c.p[0] <= 1) 0.5 else (1 + (t - 1) / (c.p[0] - 1)) / 2;
        },
        .drive => num / (@max(1e-3, c.p[0]) * d),
        .crush, .noise => num / 100 / d,
        .liquid => 0.5 + (num / 100 - 0.5) / d,
        .pitch => (num / (@max(1e-3, c.p[0]) * d) + 1) / 2,
    });
}

fn clampY(v: f64) f32 {
    return @floatCast(std.math.clamp(v, 0, 1));
}

/// A length in ticks as a musician writes it: "1/16", "1/8T", "1/4.", "2 bars", "1.50 beats".
pub fn length(t: core.Tick, beats_per_bar: u8, buf: []u8) []const u8 {
    const names = [_]struct { f64, []const u8 }{
        .{ 0.0625, "1/64" }, .{ 0.125, "1/32" }, .{ 1.0 / 6.0, "1/16T" }, .{ 0.25, "1/16" }, .{ 1.0 / 3.0, "1/8T" }, .{ 0.375, "1/16." },
        .{ 0.5, "1/8" },     .{ 0.75, "1/8." },  .{ 1, "1/4" },           .{ 1.5, "1/4." },  .{ 2, "1/2" },
    };
    const q = @as(f64, @floatFromInt(t)) / tpq;
    const bar: f64 = @floatFromInt(@max(1, beats_per_bar));
    const bars = q / bar;
    if (bars >= 0.999 and @abs(bars - @round(bars)) < 0.001) return std.fmt.bufPrint(buf, "{d:.0} bar{s}", .{ bars, if (bars > 1.5) "s" else "" }) catch "";
    for (names) |n| if (@abs(q - n[0]) < 0.001) return n[1];
    return std.fmt.bufPrint(buf, "{d:.2} beats", .{q}) catch "";
}

test "D192 units: every kind reads in real units and types back to the same curve value" {
    const t = std.testing;
    var b: [32]u8 = undefined;
    var time: Ctx = .{ .kind = .time, .loop = 4 * tpq };
    try t.expectEqualStrings("1.50 beats back", text(time, 0.125, 0.5, &b));
    try t.expectEqualStrings("Now", text(time, 0.9, 0.5, &b));
    try t.expectApproxEqAbs(@as(f32, 0.125), parse(time, "1.5", 0.5).?, 1e-6);
    time.p[0] = P.time_look_back;
    try t.expectEqualStrings("1.00 beat back", text(time, 0.75, 0.1, &b));
    try t.expectEqualStrings("-4.3 dB", text(.{ .kind = .volume }, parse(.{ .kind = .volume }, "-4.3 dB", 0).?, 0, &b));
    try t.expectEqualStrings("-inf dB", text(.{ .kind = .volume }, 0, 0, &b));
    try t.expectEqualStrings("0.0 dB", text(.{ .kind = .volume }, 1, 0, &b));
    try t.expectEqualStrings("25L", text(.{ .kind = .pan }, parse(.{ .kind = .pan }, "25L", 0).?, 0, &b));
    try t.expectEqualStrings("Centre", text(.{ .kind = .pan }, parse(.{ .kind = .pan }, "c", 0).?, 0, &b));
    try t.expectEqualStrings("1.20 kHz", text(.{ .kind = .filter_cutoff }, parse(.{ .kind = .filter_cutoff }, "1.2k", 0).?, 0, &b));
    const pitch: Ctx = .{ .kind = .pitch, .p = P.moduleDefaults(.pitch) };
    try t.expectEqualStrings("+7 st", text(pitch, parse(pitch, "+7", 0).?, 0, &b));
    for (std.enums.values(P.ShapeTarget)) |k| for ([_]f64{ 0.4, 1 }) |d| for ([_]f64{ 0.1, 0.35, 0.5, 0.8 }) |y| {
        var c: Ctx = .{ .kind = k, .depth = d, .p = P.moduleDefaults(k) };
        if (k == .pitch) c.p[1] = 0;
        const v = real(c, y, 0.9);
        var nb: [24]u8 = undefined;
        const s = try std.fmt.bufPrint(&nb, "{d:.6}", .{v});
        try t.expectApproxEqAbs(@as(f32, @floatCast(y)), parse(c, s, 0.9).?, 1e-3);
    };
    try t.expect(parse(.{ .kind = .volume }, "abc", 0) == null);
    try t.expectEqualStrings("1/8T", length(@divExact(core.time.ticks_per_quarter, 3), 4, &b));
    try t.expectEqualStrings("2 bars", length(8 * core.time.ticks_per_quarter, 4, &b));
    try t.expectEqualStrings("1.25 beats", length(@divExact(core.time.ticks_per_quarter * 5, 4), 4, &b));
}
