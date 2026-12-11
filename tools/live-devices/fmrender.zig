//! D100 live-devices: offline render of notes through dsp/fm.zig for calibration.
//!   fmrender <patch.txt> <notes.txt> <out.wav> <seconds>
//! patch.txt: "key value" lines (op0.ratio, op0.level, ..., alg, volume, tone, spread, time);
//! notes.txt: "t_s dur_s key vel(0..127)" lines.
const std = @import("std");
const wav = @import("wav");
const fm = @import("fm");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const ar = init.arena.allocator();
    const args = try init.minimal.args.toSlice(ar);
    const cwd = std.Io.Dir.cwd();
    var p: fm.Patch = .{};
    const ptxt = try cwd.readFileAlloc(io, args[1], ar, .limited(1 << 20));
    var it = std.mem.splitScalar(u8, ptxt, '\n');
    while (it.next()) |line| {
        var t = std.mem.tokenizeScalar(u8, line, ' ');
        const k = t.next() orelse continue;
        const v = try std.fmt.parseFloat(f32, t.next() orelse continue);
        if (std.mem.startsWith(u8, k, "op")) {
            const i = k[2] - '0';
            const f = k[4..];
            const o = &p.ops[i];
            inline for (.{ "ratio", "level", "initial", "peak", "sustain", "a_ms", "d_ms", "r_ms", "vel", "fb", "fixed_hz" }) |name| {
                if (std.mem.eql(u8, f, name)) @field(o, name) = v;
            }
            if (std.mem.eql(u8, f, "on")) o.on = v > 0.5;
            if (std.mem.eql(u8, f, "fixed")) o.fixed = v > 0.5;
            if (std.mem.eql(u8, f, "retrig")) o.retrig = v > 0.5;
        } else {
            inline for (.{ "volume", "pan", "tone", "spread", "transpose", "time" }) |name| {
                if (std.mem.eql(u8, k, name)) @field(p, name) = v;
            }
            if (std.mem.eql(u8, k, "alg")) p.alg = @intFromFloat(v);
            if (std.mem.eql(u8, k, "retrigger")) p.retrigger = v > 0.5;

            if (std.mem.eql(u8, k, "voices")) p.voices = @intFromFloat(v);
            if (std.mem.startsWith(u8, k, "mods")) {
                if (p.route == null) p.route = .{ .mods = .{ 0, 0, 0, 0 }, .carriers = 0 };
                p.route.?.mods[k[4] - '0'] = @intFromFloat(v);
            }
            if (std.mem.eql(u8, k, "car")) {
                if (p.route == null) p.route = .{ .mods = .{ 0, 0, 0, 0 }, .carriers = 0 };
                p.route.?.carriers = @intFromFloat(v);
            }
            inline for (.{ "index", "tone_hz", "spread_st", "fb" }) |name| {
                if (std.mem.eql(u8, k, "k." ++ name)) @field(p.k, name) = v;
            }
        }
    }
    const Ev = struct { t: usize, on: bool, key: u8, vel: f32, id: i32 };
    var evs: std.ArrayList(Ev) = .empty;
    const ntxt = try cwd.readFileAlloc(io, args[2], ar, .limited(1 << 24));
    var it2 = std.mem.splitScalar(u8, ntxt, '\n');
    var id: i32 = 0;
    const fs: f64 = 48000;
    while (it2.next()) |line| {
        var t = std.mem.tokenizeScalar(u8, line, ' ');
        const t0 = try std.fmt.parseFloat(f64, t.next() orelse continue);
        const d = try std.fmt.parseFloat(f64, t.next() orelse continue);
        const key: u8 = @intFromFloat(try std.fmt.parseFloat(f64, t.next() orelse continue));
        const vel = try std.fmt.parseFloat(f32, t.next() orelse continue);
        id += 1;
        try evs.append(ar, .{ .t = @intFromFloat(@ceil(t0 * fs)), .on = true, .key = key, .vel = vel / 127, .id = id });
        try evs.append(ar, .{ .t = @intFromFloat(@ceil((t0 + d) * fs)), .on = false, .key = key, .vel = 0, .id = id });
    }
    std.mem.sort(Ev, evs.items, {}, struct {
        fn lt(_: void, a: Ev, b: Ev) bool {
            return a.t < b.t or (a.t == b.t and !a.on and b.on);
        }
    }.lt);
    const secs = try std.fmt.parseFloat(f64, args[4]);
    const n: usize = @intFromFloat(secs * fs);
    const l = try ar.alloc(f32, n);
    const r = try ar.alloc(f32, n);
    @memset(l, 0);
    @memset(r, 0);
    var s = fm.Synth.init(fs);
    var pos: usize = 0;
    var ei: usize = 0;
    while (pos < n) {
        while (ei < evs.items.len and evs.items[ei].t <= pos) : (ei += 1) {
            const e = evs.items[ei];
            if (e.on) s.noteOn(&p, e.key, e.vel, e.id) else s.noteOff(e.key, e.id);
        }
        var end = @min(n, pos + 64);
        if (ei < evs.items.len) end = @min(end, @max(evs.items[ei].t, pos + 1));
        s.process(&p, l[pos..end], r[pos..end]);
        pos = end;
    }
    try wav.writeFile(gpa, io, cwd, args[3], &.{ l, r }, 48000, .f32);
}
