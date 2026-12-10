//! R23 benchmark: `zig build bench` (ReleaseFast). Numbers go into docs/research/R23-rct-building.md.
const std = @import("std");
const tm = @import("tilemap");
const Map = tm.Map;
const print = std.debug.print;

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

var sink: u64 = 0;

fn report(name: []const u8, ns: u64, ops: u64) void {
    const per = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(@max(ops, 1)));
    print("  {s:<44} {d:>10.1} ns/op   ({d} ops, {d:.2} ms)\n", .{ name, per, ops, @as(f64, @floatFromInt(ns)) / 1e6 });
}

fn runSize(alloc: std.mem.Allocator, side: u16, modules: u32) !void {
    const tiles: u32 = @as(u32, side) * side;
    const cap: u32 = tiles * 4;
    var m = try Map.init(alloc, side, side, cap, 14);
    defer m.deinit();
    var prng = std.Random.DefaultPrng.init(0x23);
    const rnd = prng.random();
    print("\nmap {d}x{d}: pool {d} elements x 16 B, total footprint {d:.2} MiB (incl. twin pool + BFS scratch)\n", .{ side, side, cap, @as(f64, @floatFromInt(m.bytes())) / (1024.0 * 1024.0) });

    // some terrain first so clearance has slopes to look at
    var t0 = now();
    var k: u32 = 0;
    while (k < tiles / 16) : (k += 1) {
        const x: i32 = rnd.intRangeLessThan(i32, 0, side - 5);
        const y: i32 = rnd.intRangeLessThan(i32, 0, side - 5);
        const r = m.raiseLand(x, y, x + 4, y + 4, rnd.boolean(), .execute);
        sink +%= @intCast(r.cost);
    }
    report("land raise/lower, 5x5 tool (execute)", now() - t0, tiles / 16);

    t0 = now();
    k = 0;
    while (k < tiles) : (k += 1) {
        const s = rnd.intRangeLessThan(i32, 0, side);
        const r = m.raiseCorner(s, rnd.intRangeLessThan(i32, 0, side), rnd.int(u2), rnd.boolean(), .query);
        sink +%= @intFromEnum(r.status);
    }
    report("corner raise (query = cost preview)", now() - t0, tiles);

    // modules
    var placed: u32 = 0;
    var tries: u32 = 0;
    t0 = now();
    while (placed < modules and tries < modules * 4) : (tries += 1) {
        const x = rnd.intRangeLessThan(i32, 0, side);
        const y = rnd.intRangeLessThan(i32, 0, side);
        const s = m.surface(x, y).*;
        const top = @max(@max(tm.cornerHeights(s.base, s.slope())[0], tm.cornerHeights(s.base, s.slope())[1]), @max(tm.cornerHeights(s.base, s.slope())[2], tm.cornerHeights(s.base, s.slope())[3]));
        const q: u4 = switch (rnd.int(u2)) {
            0 => 0b0001,
            1 => 0b0011,
            2 => 0b1100,
            3 => 0xF,
        };
        const z = top + 4 * rnd.intRangeLessThan(u8, 0, 3);
        const r = m.placeModule(x, y, z, 4, q, rnd.int(u2), 1, .execute);
        if (r.ok()) placed += 1;
    }
    report("place module (query+execute, random)", now() - t0, tries);
    print("    placed {d} modules, {d} live elements, pool high-water {d}\n", .{ placed, m.live, m.end });

    t0 = now();
    k = 0;
    const nq: u32 = 2_000_000;
    while (k < nq) : (k += 1) {
        const r = m.clearance(rnd.intRangeLessThan(i32, 0, side), rnd.intRangeLessThan(i32, 0, side), 20, 24, 0xF, 0);
        sink +%= @intFromEnum(r.status);
    }
    report("clearance query (random tile)", now() - t0, nq);

    // ghost preview cycle: what happens on every mouse move with a tool armed
    t0 = now();
    k = 0;
    const ng: u32 = 200_000;
    while (k < ng) : (k += 1) {
        const x = rnd.intRangeLessThan(i32, 0, side - 3);
        const y = rnd.intRangeLessThan(i32, 0, side - 3);
        const r = m.placeLarge(x, y, 3, 2, rnd.int(u2), 60, 6, 9, .ghost);
        sink +%= @intFromEnum(r.status);
        sink +%= m.clearGhosts(x - 3, y - 3, x + 3, y + 3);
    }
    report("ghost 3x2 large object + sweep (mouse move)", now() - t0, ng);

    // waterway: a serpentine channel over the whole map at a fixed height above the land
    const wz: u8 = 120;
    var laid: u32 = 0;
    t0 = now();
    var y: i32 = 0;
    while (y < side) : (y += 2) {
        var x: i32 = 0;
        while (x < side) : (x += 1) {
            if (m.placeLink(.channel, x, y, wz, null, false, .execute).ok()) laid += 1;
        }
        const turn_x: i32 = if (@mod(@divTrunc(y, 2), 2) == 0) side - 1 else 0;
        if (y + 1 < side and m.placeLink(.channel, turn_x, y + 1, wz, null, false, .execute).ok()) laid += 1;
    }
    report("lay channel tile + auto-join", now() - t0, laid);
    t0 = now();
    const reach = m.flowReach(0, 0, wz);
    report("flow flood fill over whole waterway", now() - t0, 1);
    print("    {d} channel tiles laid, {d} reachable\n", .{ laid, reach });
    _ = m.placeDam(@divTrunc(side, 2), 0, wz, 1, .execute);
    t0 = now();
    const reach2 = m.flowReach(0, 0, wz);
    report("flow flood fill after one dam", now() - t0, 1);
    print("    reachable after dam: {d}\n", .{reach2});

    // painter
    const inst = try alloc.alloc(Map.Instance, m.live + 16);
    defer alloc.free(inst);
    const frames: u32 = 100;
    t0 = now();
    var f: u32 = 0;
    var count: u32 = 0;
    while (f < frames) : (f += 1) {
        count = m.emit(@intCast(f & 3), 255, inst);
        sink +%= @as(u16, @bitCast(inst[count / 2].sx));
    }
    report("emit whole map back-to-front (frame)", now() - t0, frames);
    print("    {d} instances/frame = {d:.2} MiB at 8 B each\n", .{ count, @as(f64, @floatFromInt(count * @sizeOf(Map.Instance))) / (1024.0 * 1024.0) });

    // one 8x8 chunk rebuild (the dirty-rect path)
    m.clearDirty();
    _ = m.placeModule(9, 9, 200, 2, 0xF, 0, 1, .execute);
    print("    one placement dirties {d} chunk(s) of 8x8 tiles\n", .{m.dirtyCount()});

    // churn then compaction
    k = 0;
    while (k < tiles) : (k += 1) {
        const x = rnd.intRangeLessThan(i32, 0, side);
        const yy = rnd.intRangeLessThan(i32, 0, side);
        _ = m.placeModule(x, yy, 230, 2, 0xF, 0, 1, .execute);
        _ = m.clearRect(x, yy, x, yy, true);
    }
    const hw = m.end;
    t0 = now();
    m.compact();
    report("compact pool (reorganise)", now() - t0, 1);
    print("    high-water {d} -> {d} live\n", .{ hw, m.end });
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    print("R23 tile map benchmark (ReleaseFast, single thread)\n", .{});
    try runSize(alloc, 64, 1_500);
    try runSize(alloc, 128, 6_000);
    try runSize(alloc, 256, 40_000);
    print("\n(sink {d})\n", .{sink});
}
