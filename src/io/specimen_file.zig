//! D142 Specimen Lab: `.specimen.json`, a Specimen as a file (its params by name and its six
//! snapshot slots), so a grown sound moves between projects.
//!
//!   {"format":"3daw-specimen","version":1,
//!    "params":{"Volume":-9,"Morph":0,…,"Star 2 Steps":8},
//!    "slots":[null,{"Volume":-9,…},null,null,null,null]}
//!
//! Params are keyed by their `core.fx.specimen_specs` name; missing ones take their defaults and
//! unknown ones are ignored, so files keep loading as the Specimen grows.
//!
//! Import also reads the patch files of the browser Specimen prototype (an object with
//! `engine.seed`): its seed hash becomes Seed A, Atonality and Grow All carry over, its branch
//! mode picks the Branches mode, the genes this genome shares become DNA edits (and locks), and
//! its first two stars become the two star generators. What has no counterpart here (per-branch
//! overrides and tuning, scales, bonds, node positions) is left out and counted in `dropped`.
const std = @import("std");
const core = @import("core");
const P = core.project;
const fx = core.fx;
const G = core.genome;
const S = fx.specimen;

pub const format_name = "3daw-specimen";
pub const version: u32 = 1;
pub const ext = "specimen.json";

pub const Patch = struct {
    fx: [fx.max_params]f32 = fx.defaults(.specimen),
    slots: [P.n_slots]P.SpecimenSlot = @splat(.{}),
    /// Import from the browser prototype: what it had that does not carry over.
    dropped: u32 = 0,
    from_prototype: bool = false,
};

fn writeParams(w: *std.json.Stringify, v: []const f32) !void {
    try w.beginObject();
    for (fx.specs(.specimen), 0..) |sp, i| {
        try w.objectField(sp.name);
        try w.write(v[i]);
    }
    try w.endObject();
}

/// The file for `d` (a Specimen device). Caller frees.
pub fn toJson(gpa: std.mem.Allocator, d: *const P.Device) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var w: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try w.beginObject();
    try w.objectField("format");
    try w.write(format_name);
    try w.objectField("version");
    try w.write(version);
    try w.objectField("params");
    try writeParams(&w, &d.fx);
    try w.objectField("slots");
    try w.beginArray();
    for (&d.slots) |*sl| if (sl.used) try writeParams(&w, &sl.fx) else try w.write(null);
    try w.endArray();
    try w.endObject();
    return out.toOwnedSlice();
}

fn num(v: std.json.Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn readParams(o: std.json.ObjectMap, out: []f32) void {
    @memcpy(out, fx.defaults(.specimen)[0..out.len]);
    for (fx.specs(.specimen), 0..) |sp, i| if (o.get(sp.name)) |v| if (num(v)) |x| {
        const f: f32 = @floatCast(x);
        if (std.math.isFinite(f)) out[i] = fx.clampReal(sp, f);
    };
}

pub const Error = error{ NotASpecimen, UnsupportedVersion };

/// Parse a `.specimen.json` (ours, or the browser prototype's).
pub fn fromJson(gpa: std.mem.Allocator, text: []const u8) !Patch {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotASpecimen;
    const root = parsed.value.object;
    if (root.get("engine")) |e| if (e == .object and e.object.get("seed") != null) return fromPrototype(root);
    const f = root.get("format") orelse return error.NotASpecimen;
    if (f != .string or !std.mem.eql(u8, f.string, format_name)) return error.NotASpecimen;
    if (root.get("version")) |v| if (num(v)) |x| if (x > version) return error.UnsupportedVersion;
    var p: Patch = .{};
    if (root.get("params")) |ps| if (ps == .object) readParams(ps.object, &p.fx);
    if (root.get("slots")) |sl| if (sl == .array) for (sl.array.items[0..@min(sl.array.items.len, P.n_slots)], 0..) |x, i| if (x == .object) {
        p.slots[i].used = true;
        readParams(x.object, &p.slots[i].fx);
    };
    return p;
}

// ---- the browser prototype's patch format (behaviour-level mapping, D6)

/// Prototype gene name → our DNA gene index.
const proto_genes = [_]struct { []const u8, usize }{
    .{ "atk", 0 },    .{ "dec", 1 },     .{ "lfoShape", 3 }, .{ "harm", 5 }, .{ "fmRatio", 6 },
    .{ "fmIndex", 7 }, .{ "noise", 8 },  .{ "cutoff", 10 },  .{ "res", 11 },
};
const proto_chrom = [_]struct { []const u8, []const usize }{
    .{ "env", &.{ 0, 1 } }, .{ "osc", &.{ 5, 8 } }, .{ "fm", &.{ 6, 7 } }, .{ "flt", &.{ 10, 11 } }, .{ "lfo", &.{3} },
};
const proto_modes = [_]struct { []const u8, f32 }{ .{ "CHROMATIC", 1 }, .{ "VELOCITY", 2 }, .{ "KEY RANGE", 3 }, .{ "LAYERED", 4 } };
const proto_shapes = [_][]const u8{ "SINE", "TICKS", "GATE", "RAMP", "CHAOS", "EUCLID" };
const proto_targets = [_]struct { []const u8, f32 }{ .{ "CUTOFF", 0 }, .{ "FM", 1 }, .{ "GROWTH", 2 } };

fn setP(p: *Patch, i: usize, x: f64) void {
    p.fx[i] = fx.clampReal(fx.specs(.specimen)[i], @floatCast(x));
}

fn fromPrototype(root: std.json.ObjectMap) Patch {
    var p: Patch = .{ .from_prototype = true };
    const e = root.get("engine").?.object;
    if (e.get("seedHash")) |h| if (num(h)) |x| setP(&p, S.seed_a, @mod(@abs(@round(x)), 10000));
    if (e.get("atonality")) |v| if (num(v)) |x| setP(&p, S.atonality, x);
    if (e.get("growAll")) |v| if (num(v)) |x| setP(&p, S.branch_grow, x);
    p.fx[S.branch_mode] = 1;
    if (e.get("bulbMode")) |v| if (v == .string) for (proto_modes) |m| if (std.mem.eql(u8, m[0], v.string)) {
        p.fx[S.branch_mode] = m[1];
    };
    // the shared genes become DNA edits relative to what Seed A grows by itself
    const seed: u32 = @intFromFloat(p.fx[S.seed_a]);
    const base = G.toDna(&G.Genome.fromSeed(seed));
    const genes = e.get("seed").?;
    if (genes == .object) {
        var it = genes.object.iterator();
        while (it.next()) |kv| {
            const k = for (proto_genes) |pg| {
                if (std.mem.eql(u8, pg[0], kv.key_ptr.*)) break pg[1];
            } else {
                p.dropped += 1;
                continue;
            };
            if (num(kv.value_ptr.*)) |x| setP(&p, S.dna0 + k, std.math.clamp(@as(f32, @floatCast(x)), 0, 1) - base[k]);
        }
    }
    var locks: u32 = 0;
    if (e.get("chromLocks")) |cl| if (cl == .object) for (proto_chrom) |c| if (cl.object.get(c[0])) |v| if (v == .bool and v.bool) {
        for (c[1]) |k| locks |= @as(u32, 1) << @intCast(k);
    };
    if (e.get("geneLocks")) |gl| if (gl == .object) for (proto_genes) |pg| if (gl.object.get(pg[0])) |v| if (v == .bool and v.bool) {
        locks |= @as(u32, 1) << @intCast(pg[1]);
    };
    p.fx[S.locks] = @floatFromInt(locks);
    if (e.get("branches")) |b| if (b == .array) for (b.array.items) |br| if (br == .object) {
        if (br.object.get("overrides")) |o| if (o == .object) {
            p.dropped += @intCast(o.object.count());
        };
        if (br.object.get("tune")) |t| if (num(t)) |x| {
            if (x != 0) p.dropped += 1;
        };
    };
    // stars: position (x, y) → angle + distance, the rest field by field
    if (root.get("stars")) |st| if (st == .array) for (st.array.items, 0..) |sv, k| {
        if (k >= S.n_stars or sv != .object) {
            p.dropped += 1;
            continue;
        }
        const o = sv.object;
        const x = if (o.get("x")) |v| num(v) orelse 0 else 0;
        const y = if (o.get("y")) |v| num(v) orelse 0 else 0;
        var ang = std.math.atan2(y, x) * 180 / std.math.pi;
        if (ang < 0) ang += 360;
        setP(&p, S.star(k, S.star_angle), ang);
        setP(&p, S.star(k, S.star_dist), @sqrt(x * x + y * y));
        if (o.get("enabled")) |v| if (v == .bool) setP(&p, S.star(k, S.star_on), if (v.bool) 1 else 0);
        if (o.get("sigType")) |v| if (v == .string) for (proto_shapes, 0..) |n, i| if (std.mem.eql(u8, n, v.string)) setP(&p, S.star(k, S.star_shape), @floatFromInt(i));
        if (o.get("targetParam")) |v| if (v == .string) {
            for (proto_targets) |t| {
                if (std.mem.eql(u8, t[0], v.string)) {
                    setP(&p, S.star(k, S.star_target), t[1]);
                    break;
                }
            } else {
                // a trigger-only star plays notes there; here it stays off
                setP(&p, S.star(k, S.star_on), 0);
                p.dropped += 1;
            }
        };
        if (o.get("rate")) |v| if (num(v)) |r| setP(&p, S.star(k, S.star_rate), r);
        if (o.get("range")) |v| if (num(v)) |r| setP(&p, S.star(k, S.star_range), r);
        if (o.get("euclidSteps")) |v| if (num(v)) |r| setP(&p, S.star(k, S.star_steps), r);
        if (o.get("euclidPulses")) |v| if (num(v)) |r| setP(&p, S.star(k, S.star_pulses), r);
    };
    return p;
}

const testing = std.testing;

test "D142 .specimen.json: params and slots round-trip; unknown names are ignored, missing ones default" {
    const gpa = testing.allocator;
    var d: P.Device = .{ .id = 5, .kind = .specimen, .fx = fx.defaults(.specimen) };
    d.fx[S.atonality] = 0.42;
    d.fx[S.dna0 + 3] = -0.25;
    d.fx[S.star(1, S.star_range)] = 2.5;
    d.slots[1] = .{ .used = true, .fx = d.fx[0..fx.common_params].* };
    d.slots[1].fx[S.seed_a] = 77;
    const text = try toJson(gpa, &d);
    defer gpa.free(text);
    const p = try fromJson(gpa, text);
    try testing.expectEqualSlices(f32, d.fx[0..fx.specs(.specimen).len], p.fx[0..fx.specs(.specimen).len]);
    try testing.expect(p.slots[1].used and !p.slots[0].used);
    try testing.expectEqual(@as(f32, 77), p.slots[1].fx[S.seed_a]);
    const q = try fromJson(gpa, "{\"format\":\"3daw-specimen\",\"version\":1,\"params\":{\"Atonality\":2,\"Nonsense\":3}}");
    try testing.expectEqual(@as(f32, 1), q.fx[S.atonality]);
    try testing.expectEqual(fx.defaults(.specimen)[S.cutoff], q.fx[S.cutoff]);
    try testing.expectError(error.NotASpecimen, fromJson(gpa, "{\"format\":\"3daw-project\"}"));
    try testing.expectError(error.UnsupportedVersion, fromJson(gpa, "{\"format\":\"3daw-specimen\",\"version\":99}"));
}

test "D142 .specimen.json: a browser-prototype patch maps onto the Specimen (seed, guardrail, genes, locks, stars)" {
    const gpa = testing.allocator;
    const text =
        \\{"v":1,"engine":{"seedHash":41456,"bulbMode":"VELOCITY","scale":"CHROMATIC","octave":0,
        \\ "atonality":0.3,"growAll":0.5,"seed":{"atk":0.9,"cutoff":0.2,"sub":0.4},
        \\ "chromLocks":{"env":false,"osc":false,"fm":true,"flt":false,"fx":false,"lfo":false},"geneLocks":{"res":true},
        \\ "branches":[{"index":0,"dist":0.2,"angle":1.57,"tune":2,"overrides":{"res":0.7}}]},
        \\ "morphBranchB":null,"morphAmount":0,
        \\ "stars":[{"x":0,"y":2,"sigType":"EUCLID","targetParam":"FM","rate":3,"radius":0.15,"range":1.4,
        \\   "maxHops":2,"euclidPulses":3,"euclidSteps":7,"swing":0,"hue":50,"enabled":true}]}
    ;
    const p = try fromJson(gpa, text);
    try testing.expect(p.from_prototype);
    try testing.expectEqual(@as(f32, 1456), p.fx[S.seed_a]);
    try testing.expectEqual(@as(f32, 0.3), p.fx[S.atonality]);
    try testing.expectEqual(@as(f32, 0.5), p.fx[S.branch_grow]);
    try testing.expectEqual(@as(f32, 2), p.fx[S.branch_mode]);
    // the Specimen grown from the file has the file's attack and cutoff genes
    var g = G.Genome.fromSeed(1456);
    var off: G.Dna = undefined;
    for (&off, 0..) |*o, k| o.* = p.fx[S.dna0 + k];
    G.applyOffset(&g, &off);
    try testing.expectApproxEqAbs(@as(f32, 0.9), G.gene(&g, 0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.2), G.gene(&g, 10), 1e-4);
    const locks: u32 = @intFromFloat(p.fx[S.locks]);
    try testing.expect(G.locked(locks, 6) and G.locked(locks, 7) and G.locked(locks, 11) and !G.locked(locks, 0));
    try testing.expectEqual(@as(f32, 1), p.fx[S.star(0, S.star_on)]);
    try testing.expectEqual(@as(f32, 5), p.fx[S.star(0, S.star_shape)]);
    try testing.expectEqual(@as(f32, 1), p.fx[S.star(0, S.star_target)]);
    try testing.expectApproxEqAbs(@as(f32, 90), p.fx[S.star(0, S.star_angle)], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 2), p.fx[S.star(0, S.star_dist)], 1e-5);
    try testing.expectEqual(@as(f32, 7), p.fx[S.star(0, S.star_steps)]);
    // sub (no gene here), one override and one tuned branch are dropped
    try testing.expectEqual(@as(u32, 3), p.dropped);
}
