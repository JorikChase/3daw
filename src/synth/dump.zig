//! `zig build synth-dump`: the engine's parameters as JSON lines on stdout, the input of
//! `scripts/gen_station_table.py` (which writes src/core/station_table.zig).
const std = @import("std");
const synth = @import("synth");

fn line(w: *std.Io.Writer, e: synth.Engine, id: usize, what: []const u8, a: usize, b: usize) !void {
    const p = e.param(id);
    try w.print("{{\"what\":\"{s}\",\"a\":{d},\"b\":{d},\"id\":{d},\"scene\":{d},\"group\":{d},\"entry\":{d},\"valtype\":{d},\"ctrltype\":{d},\"mod\":{d},\"voice\":{d},\"sync\":{d},\"bip\":{d},\"min\":{d},\"max\":{d},\"def\":{d},\"name\":\"{s}\",\"storage\":\"{s}\",\"text\":[", .{ what, a, b, id, p.scene, p.group, p.entry, p.valtype, p.ctrltype, p.modulatable, p.per_voice, p.can_sync, p.bipolar, p.min, p.max, p.def, std.mem.sliceTo(&p.name, 0), std.mem.sliceTo(&p.storage, 0) });
    var buf: [128]u8 = undefined;
    const n: usize = if (p.valtype == 2) 5 else @intFromFloat(@min(p.max - p.min + 1, 140));
    for (0..n) |i| {
        const v = if (p.valtype == 2) p.min + (p.max - p.min) * @as(f32, @floatFromInt(i)) / 4 else p.min + @as(f32, @floatFromInt(i));
        if (i > 0) try w.writeAll(",");
        try w.writeAll("\"");
        for (e.text(id, v, &buf)) |ch| if (ch == '"' or ch == '\\') try w.print("\\{c}", .{ch}) else if (ch >= 32) try w.writeByte(ch);
        try w.writeAll("\"");
    }
    try w.writeAll("]}\n");
}

pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writer(init.io, &buf);
    const w = &fw.interface;
    const e = synth.Engine.create(48_000) orelse return error.EngineMissing;
    defer e.destroy();
    e.seal();
    for (0..synth.Engine.paramCount()) |i| try line(w, e, i, "param", 0, 0);
    // the first oscillator of scene A and the first effect slot, once per type
    const osc0 = blk: {
        for (0..synth.Engine.paramCount()) |i| if (std.mem.eql(u8, std.mem.sliceTo(&e.param(i).storage, 0), "a_osc1_param0")) break :blk i;
        return error.NoOsc;
    };
    const fx0 = blk: {
        for (0..synth.Engine.paramCount()) |i| if (std.mem.eql(u8, std.mem.sliceTo(&e.param(i).storage, 0), "fx1_p0")) break :blk i;
        return error.NoFx;
    };
    for (0..12) |t| {
        e.oscType(0, 0, t);
        for (0..7) |k| try line(w, e, osc0 + k, "osc", t, k);
    }
    const n_fx: usize = 32;
    for (0..n_fx) |t| {
        e.fxType(0, t);
        e.seal();
        for (0..12) |k| try line(w, e, fx0 + k, "fx", t, k);
    }
    // each filter type's subtypes (a_filter1_type is right before a_filter1_subtype)
    const ft = blk: {
        for (0..synth.Engine.paramCount()) |i| if (std.mem.eql(u8, std.mem.sliceTo(&e.param(i).storage, 0), "a_filter1_type")) break :blk i;
        return error.NoFilter;
    };
    for (0..@intFromFloat(e.param(ft).max + 1)) |t| {
        e.set(ft, @floatFromInt(t));
        try line(w, e, ft + 1, "sub", t, 0);
    }
    try w.flush();
}
