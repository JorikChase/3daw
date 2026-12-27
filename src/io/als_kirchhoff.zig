//! Kirchhoff-EQ in a Live set → our EQ, from the settings saved in the user's own set (D180). The
//! plug-in keeps its state as JSON text of normalised 0..1 values; the scales below are what it
//! shows for them (10 Hz..30 kHz, ±30 dB, Q 0.025..40, all measured through its public parameters).
//! Nothing of the plug-in itself is used.
const std = @import("std");
const core = @import("core");
const P = core.project;

pub const Result = struct {
    bands: [P.eq_bands]core.EqBand = @splat(.{}),
    config: P.EqConfig = .{},
    bypassed: bool = false,
    losses: []const []const u8 = &.{},
};

pub const Error = error{ BadState, OutOfMemory };

pub fn isKirchhoff(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, "Kirchhoff-EQ");
}

/// The JSON object that holds the bands: from its first brace to the matching one.
fn jsonText(blob: []const u8) ?[]const u8 {
    const key = std.mem.indexOf(u8, blob, "\"Band1 Used\"") orelse return null;
    const from = std.mem.indexOfScalar(u8, blob[0..key], '{') orelse return null;
    var depth: usize = 0;
    var quoted = false;
    var i = from;
    while (i < blob.len) : (i += 1) {
        const ch = blob[i];
        if (quoted) {
            if (ch == '\\') i += 1 else if (ch == '"') quoted = false;
        } else switch (ch) {
            '"' => quoted = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return blob[from .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

const Obj = struct {
    o: std.json.ObjectMap,

    /// A normalised value (stored as decimal text), 0..1.
    fn get(s: Obj, key: []const u8, default: f64) f64 {
        const v = s.o.get(key) orelse return default;
        const x = switch (v) {
            .string => |t| std.fmt.parseFloat(f64, t) catch return default,
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => return default,
        };
        return if (std.math.isFinite(x)) std.math.clamp(x, 0, 1) else default;
    }
    fn band(s: Obj, n: usize, comptime key: []const u8, default: f64) f64 {
        var buf: [64]u8 = undefined;
        return s.get(std.fmt.bufPrint(&buf, "Band{d} " ++ key, .{n}) catch return default, default);
    }
};

pub fn convert(ar: std.mem.Allocator, blob: []const u8) Error!Result {
    const text = jsonText(blob) orelse return error.BadState;
    const root = std.json.parseFromSliceLeaky(std.json.Value, ar, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadState,
    };
    if (root != .object) return error.BadState;
    const s: Obj = .{ .o = root.object };
    var r: Result = .{ .bypassed = s.get("Bypass", 0) >= 0.5 };
    var loss: std.ArrayList([]const u8) = .empty;
    const near = struct {
        fn f(a: f64, b: f64) bool {
            return @abs(a - b) < 1e-4;
        }
    }.f;

    r.config.gain_scale = @floatCast(std.math.clamp(4 * s.get("Gain Scale", 0.75) - 2, 0, 2));
    if (s.get("Gain Scale", 0.75) < 0.5 - 1e-4) try loss.append(ar, "an inverted gain scale");
    const vol = s.get("Master Vol.", 0.5);
    if (vol >= 0.5) r.config.out_gain_db = @floatCast((vol - 0.5) * 72) else try loss.append(ar, "the output volume");
    if (r.config.out_gain_db > 24) r.config.out_gain_db = 24;
    if (!near(s.get("Pan", 0.5), 0.5) or !near(s.get("Width", 0.5), 0.5) or !near(s.get("Side Vol.", 0.76), 0.76)) try loss.append(ar, "the output pan, width or side volume");
    if (s.get("Phase Mode", 0) > 0) try loss.append(ar, "its phase mode (zero latency used)");
    if (s.get("Enable Auto Gain", 0) >= 0.5) r.config.auto_gain = true;
    if (s.get("Invert Phase", 0) >= 0.5) try loss.append(ar, "the inverted polarity");

    var n: usize = 0;
    for (1..33) |i| {
        if (s.band(i, "Used", 0) < 0.5) continue;
        if (n >= P.eq_bands) {
            try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: only {d} bands fit", .{ i, P.eq_bands }));
            continue;
        }
        const kind: core.project.EqBandKind = switch (@as(u32, @intFromFloat(@round(s.band(i, "Type", 3.0 / 71.0) * 71)))) {
            0 => .high_cut,
            1 => .low_cut,
            3 => .bell,
            4 => blk: {
                try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: taken for a low shelf (its type is assumed)", .{i}));
                break :blk .low_shelf;
            },
            else => |t| {
                try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: filter type {d}", .{ i, t }));
                continue;
            },
        };
        if (P.eqIsCut(kind)) try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: its cut slope (12 dB/oct used)", .{i}));
        if (s.band(i, "Stereo Placement", 0) > 0) try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: its stereo placement", .{i}));
        if (s.band(i, "Dyn. On", 0) >= 0.5) try loss.append(ar, try std.fmt.allocPrint(ar, "band {d}: its dynamics", .{i}));
        r.bands[n] = .{
            .on = true,
            .bypass = s.band(i, "Enabled", 1) < 0.5,
            .kind = kind,
            .freq_hz = @floatCast(std.math.clamp(10 * std.math.pow(f64, 3000, s.band(i, "Freq.", 0.5)), 10, 30_000)),
            .gain_db = @floatCast((s.band(i, "Gain", 0.5) - 0.5) * 60),
            .q = @floatCast(std.math.clamp(0.025 * std.math.pow(f64, 1600, s.band(i, "Q", 0.5)), 0.025, 40)),
        };
        if (!P.validEqBand(r.bands[n])) return error.BadState;
        n += 1;
    }
    r.losses = loss.items;
    return r;
}

const testing = std.testing;

test "Kirchhoff state: scales, unused and disabled bands, a type we lack" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const blob = "VstW\x00\x08{ \"Bypass\": \"0.0\", \"Master Vol.\": \"0.75\", \"Gain Scale\": \"0.75\", \"Note\": \"a } brace\"," ++
        "\"Band1 Used\": \"1.0\", \"Band1 Enabled\": \"1.0\", \"Band1 Type\": \"0.04225352112676056\", \"Band1 Freq.\": \"0.5751884543241926\", \"Band1 Gain\": \"0.3\", \"Band1 Q\": \"0.5\"," ++
        "\"Band2 Used\": \"0.0\", \"Band2 Gain\": \"1.0\"," ++
        "\"Band3 Used\": \"1.0\", \"Band3 Enabled\": \"0.0\", \"Band3 Type\": \"0.04225352112676056\", \"Band3 Freq.\": \"0.75\", \"Band3 Gain\": \"0.75\", \"Band3 Q\": \"0.75\"," ++
        "\"Band4 Used\": \"1.0\", \"Band4 Type\": \"0.5070422291755676\"," ++
        "\"BackState\": { \"Band1 Used\": \"0.0\" } }\x00tail";
    const r = try convert(arena.allocator(), blob);
    try testing.expectEqual(@as(usize, 1), r.losses.len);
    try testing.expectApproxEqAbs(@as(f32, 18), r.config.out_gain_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1), r.config.gain_scale, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1000), r.bands[0].freq_hz, 0.01);
    try testing.expectApproxEqAbs(@as(f32, -12), r.bands[0].gain_db, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1), r.bands[0].q, 1e-4);
    try testing.expect(r.bands[1].on and r.bands[1].bypass);
    try testing.expectApproxEqAbs(@as(f32, 4053.6), r.bands[1].freq_hz, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 6.325), r.bands[1].q, 1e-3);
    try testing.expect(!r.bands[2].on);
    try testing.expectError(error.BadState, convert(arena.allocator(), "no settings here"));
    try testing.expectError(error.BadState, convert(arena.allocator(), "{\"Band1 Used\": \"1.0\""));
}
