//! Live's built-in devices in an `.als` → 3DAW devices or track settings (M4).
//!
//! Clean-room (D2, D25): only the values the set's XML stores are read; the mapping follows
//! Live's documented controls, never its binaries.
//! - EQ Eight (`Eq8`): eight bands, `Bands.N/ParameterA/{IsOn, Mode, Freq, Gain, Q}` (ParameterB
//!   is the second channel in L/R or M/S mode), `Scale` (gain scale), `GlobalGain`, `Mode`.
//!   Filter modes in the order of Live's manual: 0 low cut 48 dB, 1 low cut 12 dB, 2 low shelf,
//!   3 bell, 4 notch, 5 high shelf, 6 high cut 12 dB, 7 high cut 48 dB.
//!   → our 8-band EQ (`core.EqBand` per band), gains × Scale; the device's own On → bypass.
//! - Utility (`StereoGain`): `Gain` (linear; `LegacyGain` dB when `LegacyMode`), `Balance`,
//!   `Mute` → folded into the track's gain, pan and mute. Phase invert, width, mono, bass mono
//!   and channel mode have no 3DAW equivalent yet and are reported.
const std = @import("std");
const core = @import("core");

pub const Kind = enum { none, eq8, utility };

pub fn kindOf(tag: []const u8) Kind {
    if (std.mem.eql(u8, tag, "Eq8")) return .eq8;
    if (std.mem.eql(u8, tag, "StereoGain")) return .utility;
    return .none;
}

pub const Band = struct { on: bool = false, mode: i64 = 3, freq: f64 = 1000, gain: f64 = 0, q: f64 = 0.71 };

pub const Builtin = struct {
    kind: Kind = .none,
    // EQ Eight
    bands: [8]Band = @splat(.{}),
    eq_mode: i64 = 0,
    scale: f64 = 1,
    global_gain: f64 = 0,
    // Utility
    gain: f64 = 1,
    legacy_gain: f64 = 0,
    legacy_mode: bool = false,
    balance: f64 = 0,
    mute: bool = false,
    phase: bool = false,
    width: f64 = 1,
    mono: bool = false,
    bass_mono: bool = false,
    channel_mode: i64 = 1,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn num(v: ?[]const u8) f64 {
    const x = std.fmt.parseFloat(f64, v orelse return 0) catch return 0;
    return if (std.math.isFinite(x)) x else 0;
}

fn yes(v: ?[]const u8) bool {
    return eq(v orelse "", "true");
}

/// One element below the device tag (`rel` = path below it), as `als_plugins.field` sees it.
pub fn field(b: *Builtin, rel: []const []const u8, value: ?[]const u8) void {
    const R = rel.len;
    switch (b.kind) {
        .none => {},
        .eq8 => {
            if (R == 1 and eq(rel[0], "Mode")) b.eq_mode = @intFromFloat(num(value));
            if (R == 2 and eq(rel[1], "Manual")) {
                if (eq(rel[0], "Scale")) b.scale = num(value);
                if (eq(rel[0], "GlobalGain")) b.global_gain = num(value);
            }
            if (R == 4 and std.mem.startsWith(u8, rel[0], "Bands.") and eq(rel[1], "ParameterA") and eq(rel[3], "Manual")) {
                const i = std.fmt.parseInt(usize, rel[0]["Bands.".len..], 10) catch return;
                if (i >= 8) return;
                const bd = &b.bands[i];
                const f = rel[2];
                if (eq(f, "IsOn")) bd.on = yes(value) else if (eq(f, "Mode")) bd.mode = @intFromFloat(num(value)) else if (eq(f, "Freq")) bd.freq = num(value) else if (eq(f, "Gain")) bd.gain = num(value) else if (eq(f, "Q")) bd.q = num(value);
            }
        },
        .utility => {
            if (R == 1 and eq(rel[0], "LegacyMode")) b.legacy_mode = yes(value);
            if (R != 2 or !eq(rel[1], "Manual")) return;
            const f = rel[0];
            if (eq(f, "Gain")) b.gain = num(value) else if (eq(f, "LegacyGain")) b.legacy_gain = num(value) else if (eq(f, "Balance")) b.balance = num(value) else if (eq(f, "Mute")) b.mute = yes(value) else if (eq(f, "PhaseInvertL") or eq(f, "PhaseInvertR")) b.phase = b.phase or yes(value) else if (eq(f, "StereoWidth")) b.width = num(value) else if (eq(f, "Mono")) b.mono = yes(value) else if (eq(f, "BassMono")) b.bass_mono = yes(value) else if (eq(f, "ChannelMode")) b.channel_mode = @intFromFloat(num(value));
        },
    }
}

/// EQ Eight band → our band (gains scaled by `Scale`, values clamped to what core accepts).
pub fn eqBand(b: *const Builtin, i: usize) core.EqBand {
    const s = b.bands[i];
    const kind: core.project.EqBandKind, const slope: u8 = switch (s.mode) {
        0 => .{ .low_cut, 48 },
        1 => .{ .low_cut, 12 },
        2 => .{ .low_shelf, 12 },
        4 => .{ .notch, 12 },
        5 => .{ .high_shelf, 12 },
        6 => .{ .high_cut, 12 },
        7 => .{ .high_cut, 48 },
        else => .{ .bell, 12 },
    };
    return .{
        .on = s.on,
        .kind = kind,
        .freq_hz = @floatCast(std.math.clamp(s.freq, 10, 30_000)),
        .gain_db = @floatCast(std.math.clamp(s.gain * b.scale, -30, 30)),
        .q = @floatCast(std.math.clamp(s.q, 0.01, 40)),
        .slope_db = slope,
    };
}

/// Utility's level in dB (−150 = silence).
pub fn utilityDb(b: *const Builtin) f32 {
    if (b.legacy_mode) return @floatCast(std.math.clamp(b.legacy_gain, -150, 35));
    if (b.gain <= 0.0000001) return -150;
    return @floatCast(std.math.clamp(20 * std.math.log10(b.gain), -150, 35));
}

/// What a Utility does that we drop (for the report), or null.
pub fn utilityLoss(b: *const Builtin) ?[]const u8 {
    if (b.phase) return "phase invert";
    if (b.mono or @abs(b.width - 1) > 1e-6) return "width/mono";
    if (b.bass_mono) return "bass mono";
    if (b.channel_mode != 1) return "channel mode";
    return null;
}

const testing = std.testing;

test "EQ Eight band modes, scale, clamps; Utility gain/balance" {
    var b: Builtin = .{ .kind = .eq8, .scale = 0.5 };
    b.bands[0] = .{ .on = true, .mode = 0, .freq = 5, .gain = 0, .q = 0.7 };
    b.bands[3] = .{ .on = true, .mode = 3, .freq = 1000, .gain = 12, .q = 2 };
    b.bands[7] = .{ .on = false, .mode = 7, .freq = 18000, .gain = 0, .q = 0.7 };
    const b0 = eqBand(&b, 0);
    try testing.expectEqual(core.project.EqBandKind.low_cut, b0.kind);
    try testing.expectEqual(@as(u8, 48), b0.slope_db);
    try testing.expectEqual(@as(f32, 10), b0.freq_hz);
    try testing.expectEqual(@as(f32, 6), eqBand(&b, 3).gain_db);
    try testing.expectEqual(core.project.EqBandKind.high_cut, eqBand(&b, 7).kind);
    try testing.expect(!eqBand(&b, 7).on);
    var u: Builtin = .{ .kind = .utility, .gain = 0.5 };
    try testing.expectApproxEqAbs(@as(f32, -6.0206), utilityDb(&u), 1e-3);
    u.legacy_mode = true;
    u.legacy_gain = -3;
    try testing.expectEqual(@as(f32, -3), utilityDb(&u));
    try testing.expect(utilityLoss(&u) == null);
    u.width = 0;
    try testing.expectEqualStrings("width/mono", utilityLoss(&u).?);
}
