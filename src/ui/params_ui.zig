//! M3 (D51): parameters as first-class UI targets. Maps hit targets (knobs, faders, EQ handles,
//! shaper sliders, plugin grid rows, ZON widgets) to `core.project.ParamAddr`, names parameters, reads
//! their current normalised value from the project, and formats values.
//! Normalised ↔ real mirrors `engine/automation.zig` `toReal`/`fromReal` (the UI cannot import the
//! engine); the app's `ParamInfo` provider, when set, is preferred for names and text.
const std = @import("std");
const core = @import("core");
const T = @import("types.zig");
const vw = @import("view.zig");
const panels = @import("layout/panels.zig");

const View = vw.View;
const Id = core.Id;
const ParamAddr = core.project.ParamAddr;
const P = core.project.params;

pub const Field = enum { gain_db, pan, width, eq_on, eq_freq, eq_gain, eq_q, shaper_depth, shaper_phase, plugin, fx };

pub fn toReal(f: Field, v_in: f32) f32 {
    const v = std.math.clamp(v_in, 0, 1);
    return switch (f) {
        .gain_db => if (v <= 0) -150 else -60 + 66 * v,
        .pan => -1 + 2 * v,
        .width => 2 * v, // D155
        .eq_on => if (v >= 0.5) 1 else 0,
        .eq_freq => 10 * std.math.pow(f32, 3000, v),
        .eq_gain => -30 + 60 * v,
        .eq_q => 0.1 * std.math.pow(f32, 400, v),
        .shaper_depth => v,
        .shaper_phase => @min(v, 0.9999),
        .plugin, .fx => v, // M5 FX: real values via core.fx (needs the spec; see `format`)
    };
}

pub fn fromReal(f: Field, x: f32) f32 {
    const v: f32 = switch (f) {
        .gain_db => if (x <= -60) 0 else (x + 60) / 66,
        .pan => (x + 1) / 2,
        .width => x / 2,
        .eq_on => if (x >= 0.5) 1 else 0,
        .eq_freq => @log(@max(x, 10) / 10) / @log(@as(f32, 3000)),
        .eq_gain => (x + 30) / 60,
        .eq_q => @log(@max(x, 0.1) / 0.1) / @log(@as(f32, 400)),
        .shaper_depth, .shaper_phase, .plugin, .fx => x,
    };
    return std.math.clamp(v, 0, 1);
}

/// Which field `addr` is (and where its owner lives).
pub fn field(p: *const core.Project, addr: ParamAddr) ?Field {
    if (p.trackIndex(addr.owner) != null) return switch (addr.param) {
        P.track_gain => .gain_db,
        P.track_pan => .pan,
        P.track_width => .width,
        else => null,
    };
    const loc = p.findDevice(addr.owner) orelse return null;
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => switch (addr.param % 8) {
            P.eq_on => .eq_on,
            P.eq_freq => .eq_freq,
            P.eq_gain => .eq_gain,
            P.eq_q => .eq_q,
            else => null,
        },
        .shaper => switch (addr.param) {
            P.shaper_depth => .shaper_depth,
            P.shaper_phase => .shaper_phase,
            else => null,
        },
        .plugin => .plugin,
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => if (addr.param < core.fx.specs(core.project.fxKind(d.kind).?).len) .fx else null,
    };
}

/// Track that owns the parameter (lanes and routes live on it).
pub fn trackOf(p: *const core.Project, addr: ParamAddr) ?Id {
    if (p.trackIndex(addr.owner) != null) return addr.owner;
    const loc = p.findDevice(addr.owner) orelse return null;
    return p.tracks.items[loc.track].id;
}

/// Current project value (normalised). Plugin params come from the `PluginParams` provider.
pub fn current(v: *const View, p: *const core.Project, addr: ParamAddr) ?f32 {
    const f = field(p, addr) orelse return null;
    if (p.trackIndex(addr.owner)) |ti| return fromReal(f, switch (f) {
        .gain_db => p.tracks.items[ti].gain_db,
        .width => p.tracks.items[ti].width,
        else => p.tracks.items[ti].pan,
    });
    const loc = p.findDevice(addr.owner).?;
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => blk: {
            const b = d.eq[@min(addr.param / 8, core.project.eq_bands - 1)];
            break :blk fromReal(f, switch (f) {
                .eq_on => @as(f32, if (b.on) 1 else 0),
                .eq_freq => b.freq_hz,
                .eq_gain => b.gain_db,
                else => b.q,
            });
        },
        .shaper => if (f == .shaper_depth) d.shape.depth else d.shape.phase,
        .plugin => panels.paramValue(v.plugin_params, addr.owner, addr.param),
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => core.fx.toNorm(core.fx.specs(core.project.fxKind(d.kind).?)[addr.param], d.fx[addr.param]),
    };
}

/// The live (modulated) value from `Status.param_values`, if the app reports one.
pub fn live(v: *const View, addr: ParamAddr) ?T.ParamValue {
    for (v.status.param_values) |pv| if (pv.addr.eql(addr)) return pv;
    return null;
}

const eq_field_names = [_][]const u8{ "On", "Freq", "Gain", "Q" };

/// Name of the parameter, written into `buf` when composed ("EQ 3 Gain").
pub fn name(v: *const View, p: *const core.Project, addr: ParamAddr, buf: []u8) []const u8 {
    if (v.param_info) |pi| if (pi.describe(pi.ctx, addr)) |d| return d.name;
    if (p.trackIndex(addr.owner)) |_| return if (addr.param == P.track_gain) "Gain" else if (addr.param == P.track_pan) "Pan" else if (addr.param == P.track_width) "Width" else "?";
    const loc = p.findDevice(addr.owner) orelse return "?";
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return switch (d.kind) {
        .eq => std.fmt.bufPrint(buf, "EQ {d} {s}", .{ addr.param / 8 + 1, eq_field_names[@min(addr.param % 8, 3)] }) catch "EQ",
        .shaper => if (addr.param == P.shaper_depth) "Shaper Depth" else "Shaper Phase",
        .plugin => blk: {
            const prov = v.plugin_params orelse break :blk std.fmt.bufPrint(buf, "Param {d}", .{addr.param}) catch "?";
            const n = prov.count(prov.ctx, addr.owner);
            var i: u32 = 0;
            while (i < n) : (i += 1) if (prov.get(prov.ctx, addr.owner, i)) |prm| if (prm.id == addr.param)
                break :blk std.fmt.bufPrint(buf, "{s}", .{prm.name}) catch "?";
            break :blk std.fmt.bufPrint(buf, "Param {d}", .{addr.param}) catch "?";
        },
        .compressor, .delay, .saturator, .limiter, .multiband, .tune, .reverb, .utility, .modfx, .autofilter, .deesser, .gate_trans, .lofi, .arpeggiator, .chord, .scale_lock, .scope, .correlation, .spectrum, .loudness, .width, .sampler, .drums, .specimen, .fm, .station => blk: {
            const ss = core.fx.specs(core.project.fxKind(d.kind).?);
            if (d.kind == .station) break :blk core.station.label(&d.fx, addr.param, buf);
            break :blk if (addr.param < ss.len) ss[addr.param].name else "?";
        },
    };
}

/// Normalised value → display text.
pub fn format(v: *const View, p: *const core.Project, addr: ParamAddr, value: f32, buf: []u8) []const u8 {
    if (v.param_info) |pi| return pi.format(pi.ctx, addr, value, buf);
    const f = field(p, addr) orelse return std.fmt.bufPrint(buf, "{d:.2}", .{value}) catch "";
    const x = toReal(f, value);
    return switch (f) {
        .gain_db => if (x <= -150) "-inf dB" else std.fmt.bufPrint(buf, "{d:.1} dB", .{x}) catch "",
        .pan => if (@abs(x) < 0.005) "C" else std.fmt.bufPrint(buf, "{d:.0}{s}", .{ @abs(x) * 50, if (x < 0) "L" else "R" }) catch "",
        .width => std.fmt.bufPrint(buf, "{d:.0}%", .{x * 100}) catch "",
        .eq_on => if (x >= 0.5) "On" else "Off",
        .eq_freq => if (x >= 1000) std.fmt.bufPrint(buf, "{d:.2} kHz", .{x / 1000}) catch "" else std.fmt.bufPrint(buf, "{d:.0} Hz", .{x}) catch "",
        .eq_gain => std.fmt.bufPrint(buf, "{d:.1} dB", .{x}) catch "",
        .eq_q => std.fmt.bufPrint(buf, "Q {d:.2}", .{x}) catch "",
        .shaper_depth => std.fmt.bufPrint(buf, "{d:.0}%", .{x * 100}) catch "",
        .shaper_phase => std.fmt.bufPrint(buf, "{d:.0} deg", .{x * 360}) catch "",
        .plugin => std.fmt.bufPrint(buf, "{d:.0}%", .{x * 100}) catch "",
        .fx => blk: {
            const loc = p.findDevice(addr.owner) orelse break :blk "";
            const k = core.project.fxKind(p.tracks.items[loc.track].devices.items[loc.device].kind) orelse break :blk "";
            const ss = core.fx.specs(k);
            if (addr.param >= ss.len) break :blk "";
            if (k == .station) break :blk core.station.text(&p.tracks.items[loc.track].devices.items[loc.device].fx, addr.param, core.fx.fromNorm(ss[addr.param], value), buf);
            break :blk core.fx.format(k, addr.param, core.fx.fromNorm(ss[addr.param], value), buf);
        },
    };
}

/// A typed value → normalised, for any parameter: every one can print itself, so look for the
/// place whose text reads the same ("1.2k", "-6", "25L", "300 ms", a choice's name). Values outside
/// the range give its nearer end; null = not a number or a name of it.
pub fn parse(v: *const View, p: *const core.Project, addr: ParamAddr, text: []const u8) ?f32 {
    const want = std.mem.trim(u8, text, " ");
    if (want.len == 0) return null;
    var b: [96]u8 = undefined;
    const steps = 512;
    for (0..steps + 1) |i| { // names and exact texts
        const u = @as(f32, @floatFromInt(i)) / steps;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, format(v, p, addr, u, &b), " "), want)) return u;
    }
    const x = number(want, number(format(v, p, addr, 1, &b), null)) orelse return null;
    var prev: ?struct { u: f32, x: f64 } = null;
    var best: ?struct { u: f32, d: f64 } = null;
    for (0..steps + 1) |i| {
        const u = @as(f32, @floatFromInt(i)) / steps;
        const q = number(format(v, p, addr, u, &b), null) orelse continue;
        const d = @abs(q.x - x.x);
        if (best == null or d < best.?.d) best = .{ .u = u, .d = d };
        if (prev) |o| if ((o.x < x.x) != (q.x < x.x) and std.math.isFinite(o.x)) {
            var lo = o.u;
            var hi = u;
            for (0..20) |_| {
                const m = (lo + hi) / 2;
                const y = number(format(v, p, addr, m, &b), null) orelse break;
                if ((y.x < x.x) == (o.x < x.x)) lo = m else hi = m;
            }
            // the text rounds: the middle of what reads the same is `hi`'s side
            return hi;
        };
        prev = .{ .u = u, .x = q.x };
    }
    return if (best) |q| q.u else null;
}

const Number = struct { x: f64, unit: enum { none, k, s, other } = .none };

/// A number with its unit folded in: k = 1000, L = left (negative), s = 1000 ms. `like`: a bare
/// number takes the unit this one was written in.
fn number(text: []const u8, like: ?Number) ?Number {
    const start = std.mem.indexOfAny(u8, text, "0123456789.-+") orelse {
        if (std.ascii.eqlIgnoreCase(text, "C") or std.ascii.eqlIgnoreCase(text, "Centre")) return .{ .x = 0 };
        return null;
    };
    const s = text[start..];
    if (std.ascii.startsWithIgnoreCase(s, "-inf")) return .{ .x = -1e9 };
    var n: usize = 0;
    while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.' or ((s[n] == '-' or s[n] == '+') and n == 0))) n += 1;
    const x = std.fmt.parseFloat(f64, if (s[0] == '+') s[1..n] else s[0..n]) catch return null;
    const u = std.mem.trim(u8, s[n..], " ");
    if (u.len == 0) return if (like != null and like.?.unit == .s) .{ .x = x * 1000, .unit = .s } else .{ .x = x };
    if (std.ascii.startsWithIgnoreCase(u, "k")) return .{ .x = x * 1000, .unit = .k };
    if (std.ascii.eqlIgnoreCase(u, "s")) return .{ .x = x * 1000, .unit = .s };
    if (std.ascii.eqlIgnoreCase(u, "l")) return .{ .x = -x, .unit = .other };
    return .{ .x = x, .unit = .other };
}

/// The parameter a hit target controls (rings, drag-to-route, Cmd-click → lane, gestures).
pub fn ofTarget(v: *const View, p: *const core.Project, t: vw.Target) ?ParamAddr {
    return switch (t) {
        .gain => |id| .{ .owner = id, .param = P.track_gain },
        .pan => |id| .{ .owner = id, .param = P.track_pan },
        .width => |id| .{ .owner = id, .param = P.track_width },
        .eq_band => |b| .{ .owner = b.dev, .param = P.eq(b.band, P.eq_gain) },
        .eq_band_toggle => |b| .{ .owner = b.dev, .param = P.eq(b.band, P.eq_on) },
        .shape_depth => |id| if (p.findDevice(id) != null) ParamAddr{ .owner = id, .param = P.shaper_depth } else null,
        .shape_phase => |id| if (p.findDevice(id) != null) ParamAddr{ .owner = id, .param = P.shaper_phase } else null,
        .plugin_param => |pr| blk: {
            const prov = v.plugin_params orelse break :blk null;
            const prm = prov.get(prov.ctx, pr.dev, pr.index) orelse break :blk null;
            break :blk .{ .owner = pr.dev, .param = prm.id };
        },
        .panel_param => |pp| .{ .owner = pp.dev, .param = pp.param },
        .panel_xy => |xy| .{ .owner = xy.dev, .param = xy.x },
        .fx_param => |fp| .{ .owner = fp.dev, .param = fp.param },
        else => null,
    };
}

/// Routes aimed at `addr` (any track), in project order.
pub fn routesTo(p: *const core.Project, addr: ParamAddr, out: []core.project.Route) []core.project.Route {
    var n: usize = 0;
    for (p.tracks.items) |*t| for (t.routes.items) |r| if (r.addr.eql(addr) and n < out.len) {
        out[n] = r;
        n += 1;
    };
    return out[0..n];
}

pub fn laneFor(p: *const core.Project, addr: ParamAddr) ?core.project.AutoLane {
    for (p.tracks.items) |*t| for (t.auto_lanes.items) |l| if (l.addr.eql(addr)) return l;
    return null;
}

// ------------------------------------------------------------------ tests

test "normalised mapping round-trips and matches the engine's anchors" {
    const t = std.testing;
    try t.expectApproxEqAbs(@as(f32, 0), toReal(.gain_db, 10.0 / 11.0), 1e-4);
    try t.expectApproxEqAbs(@as(f32, 6), toReal(.gain_db, 1), 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1000), toReal(.eq_freq, fromReal(.eq_freq, 1000)), 0.05);
    try t.expectApproxEqAbs(@as(f32, 0.5), fromReal(.pan, 0), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 1.2), toReal(.eq_q, fromReal(.eq_q, 1.2)), 1e-4);
}
