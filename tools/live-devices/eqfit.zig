//! D100 live-devices: fit 3DAW EQ bands (dsp/eq.zig, matched design) to a measured magnitude
//! response — how linear Live devices (Cabinet) become a 3DAW EQ with their measured sound.
//!
//!   eqfit <tf.json> <n_bells> [lo_hz] [hi_hz]
//! tf.json: `lab tf` output ([[hz, dbL, dbR], ...]). Prints the fitted bands as JSON and the RMS
//! error (dB) over [lo_hz, hi_hz]. Coordinate search with shrinking steps from a few starts.
const std = @import("std");
const eq = @import("eq");
const wav = @import("wav");

const fs = 48000.0;
const max_bands = 12;

const Model = struct {
    n: usize,
    b: [max_bands]eq.Band,

    fn db(m: *const Model, f: f64) f64 {
        var s: f64 = 0;
        var cs: [eq.max_sections]eq.Coefs = undefined;
        for (m.b[0..m.n]) |b| {
            const k = eq.design(b, fs, .matched, &cs);
            for (cs[0..k]) |c| s += c.magDb(f, fs);
        }
        return s;
    }
};

fn err(m: *const Model, pts: []const [2]f64) f64 {
    var e: f64 = 0;
    for (pts) |p| {
        const d = m.db(p[0]) - p[1];
        e += d * d;
    }
    return @sqrt(e / @as(f64, @floatFromInt(pts.len)));
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ar = init.arena.allocator();
    const args = try init.minimal.args.toSlice(ar);
    if (std.mem.eql(u8, args[1], "apply")) return apply(init, ar, args);
    const txt = try std.Io.Dir.cwd().readFileAlloc(io, args[1], ar, .limited(1 << 20));
    const nb = try std.fmt.parseInt(usize, args[2], 10);
    const lo: f64 = if (args.len > 3) try std.fmt.parseFloat(f64, args[3]) else 30;
    const hi: f64 = if (args.len > 4) try std.fmt.parseFloat(f64, args[4]) else 16000;
    const parsed = try std.json.parseFromSlice([][3]f64, ar, txt, .{});
    var pts: std.ArrayList([2]f64) = .empty;
    for (parsed.value) |p| {
        if (p[0] < lo or p[0] > hi or p[1] < -200) continue;
        try pts.append(ar, .{ p[0], 0.5 * (p[1] + p[2]) });
    }
    var best: Model = undefined;
    var best_e: f64 = 1e9;
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..6) |start| {
        var m: Model = .{ .n = 3 + nb, .b = undefined };
        m.b[0] = .{ .type = .low_cut, .freq = 60, .slope_db = if (start % 2 == 0) 12 else 24 };
        m.b[1] = .{ .type = .high_cut, .freq = 6000, .slope_db = if (start % 3 == 0) 24 else 12 };
        m.b[2] = .{ .type = .bell, .freq = 1000, .gain_db = 0, .q = 0.3 }; // broad level
        for (0..nb) |i| m.b[3 + i] = .{ .type = .bell, .freq = 80 * std.math.pow(f64, 2, 7.5 * (@as(f64, @floatFromInt(i)) + rnd.float(f64)) / @as(f64, @floatFromInt(nb))), .gain_db = 0, .q = 1.5 };
        var e = err(&m, pts.items);
        var step: f64 = 1;
        while (step > 0.002) : (step *= 0.7) {
            for (0..40) |_| {
                var improved = false;
                for (0..m.n) |i| {
                    // per band: log-freq, gain, log-q
                    for (0..3) |which| {
                        for ([_]f64{ -1, 1 }) |dir| {
                            var t = m;
                            const b = &t.b[i];
                            switch (which) {
                                0 => b.freq = std.math.clamp(b.freq * std.math.pow(f64, 2, dir * step), 20, 20000),
                                1 => {
                                    if (!eq.hasGain(b.type)) continue;
                                    b.gain_db = std.math.clamp(b.gain_db + dir * step * 6, -30, 30);
                                },
                                else => {
                                    if (b.type == .low_cut or b.type == .high_cut) {
                                        if (b.q == 0.7071 and dir < 0) continue;
                                    }
                                    b.q = std.math.clamp(b.q * std.math.pow(f64, 2, dir * step), 0.1, 12);
                                },
                            }
                            const e2 = err(&t, pts.items);
                            if (e2 < e) {
                                m = t;
                                e = e2;
                                improved = true;
                            }
                        }
                    }
                }
                if (!improved) break;
            }
        }
        if (e < best_e) {
            best_e = e;
            best = m;
        }
    }
    var buf: [4096]u8 = undefined;
    var wr = std.Io.File.stdout().writer(io, &buf);
    const w = &wr.interface;
    try w.print("{{\"rms_db\":{d:.2},\"bands\":[", .{best_e});
    for (best.b[0..best.n], 0..) |b, i| {
        try w.print("{s}[\"{s}\",{d:.1},{d:.2},{d:.3},{d}]", .{ if (i > 0) "," else "", @tagName(b.type), b.freq, b.gain_db, b.q, b.slope_db });
    }
    try w.writeAll("]}\n");
    try w.flush();
}

/// eqfit apply <fit.json> <in.wav> <out.wav> [wet]: run the fitted bands over a file (both
/// channels), optionally mixed with the dry signal (Dry/Wet).
fn apply(init: std.process.Init, ar: std.mem.Allocator, args: []const [:0]const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const cwd = std.Io.Dir.cwd();
    const txt = try cwd.readFileAlloc(io, args[2], ar, .limited(1 << 20));
    const Fit = struct { rms_db: f64, bands: [][5]std.json.Value };
    const fit = try std.json.parseFromSlice(Fit, ar, txt, .{ .ignore_unknown_fields = true });
    var a = try wav.readFile(gpa, io, cwd, args[3]);
    defer a.deinit(gpa);
    const wet: f64 = if (args.len > 5) try std.fmt.parseFloat(f64, args[5]) else 1;
    var secs: std.ArrayList(eq.Coefs) = .empty;
    for (fit.value.bands) |b| {
        const num = struct {
            fn f(v: std.json.Value) f64 {
                return switch (v) {
                    .float => |x| x,
                    .integer => |x| @floatFromInt(x),
                    else => 0,
                };
            }
        }.f;
        const band: eq.Band = .{ .type = std.meta.stringToEnum(eq.BandType, b[0].string).?, .freq = num(b[1]), .gain_db = num(b[2]), .q = num(b[3]), .slope_db = @intFromFloat(num(b[4])) };
        var cs: [eq.max_sections]eq.Coefs = undefined;
        const k = eq.design(band, fs, .matched, &cs);
        try secs.appendSlice(ar, cs[0..k]);
    }
    var out: [2][]f32 = undefined;
    for (0..2) |c| {
        const x = a.channels[@min(c, a.channels.len - 1)];
        out[c] = try ar.alloc(f32, x.len);
        for (x, out[c]) |v, *o| o.* = v;
        for (secs.items) |cf| {
            var z1: f64 = 0;
            var z2: f64 = 0;
            for (out[c]) |*o| {
                const in: f64 = o.*;
                const y = cf.b0 * in + z1;
                z1 = cf.b1 * in - cf.a1 * y + z2;
                z2 = cf.b2 * in - cf.a2 * y;
                o.* = @floatCast(y);
            }
        }
        for (x, out[c]) |v, *o| o.* = @floatCast(wet * o.* + (1 - wet) * v);
    }
    try wav.writeFile(gpa, io, cwd, args[4], &.{ out[0], out[1] }, a.sample_rate, .f32);
}
