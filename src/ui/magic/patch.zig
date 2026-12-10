//! D110 (1): the cauldron → note ball patch contract, 3DAW's side (docs/magic/patch-contract.md).
//!
//! The cauldron synth panel (built separately) and 3DAW exchange **one ZON document**: a patch =
//! a native instrument (Specimen genome / sampler / drums, params by `core.fx` spec name) + an FX
//! chain (native devices, params by spec name), plus the ingredients and brew that made it (kept
//! so the panel can reopen it; 3DAW does not interpret them). "Make ball" turns the current patch
//! into a ball type: a 3MAGIC source whose output track plays that instrument and chain.
//!
//! `parse` / `write` are the contract; `brew` is a **stub panel** (deterministic ingredients →
//! patch) so the pipeline is playable and testable before the real panel lands.
const std = @import("std");
const core = @import("core");

const F = core.fx;
const P = core.project;

pub const format = "3daw-patch";
pub const version: u32 = 1;

pub const Param = struct { name: []const u8, value: f32 };

pub const Instrument = struct {
    /// specimen | sampler | drums
    kind: []const u8 = "specimen",
    /// Optional factory / user instrument preset loaded before `params` (e.g. a drum kit).
    preset: []const u8 = "",
    params: []const Param = &.{},
};

pub const Fx = struct {
    /// A native effect device: eq is not here (vials own the EQ); compressor, delay, saturator,
    /// limiter, multiband, reverb, width.
    kind: []const u8,
    params: []const Param = &.{},
    bypass: bool = false,
};

/// Where the brew sits (the panel's map and gestures); 3DAW stores it and never reads it.
pub const Brew = struct {
    /// -1 order … 1 chaos
    order_chaos: f32 = 0,
    /// -1 earth … 1 ether
    earth_ether: f32 = 0,
    /// mortar extraction depth 0..1
    grind: f32 = 0,
    /// heat sink 0..1
    heat: f32 = 0,
};

pub const Patch = struct {
    format: []const u8 = format,
    version: u32 = version,
    name: []const u8 = "Untitled",
    /// 0xRRGGBB: the ball colour on the map and the output track's colour.
    color: u32 = 0xffae48,
    /// Ingredient ids, in the order they went in.
    ingredients: []const []const u8 = &.{},
    brew: Brew = .{},
    instrument: Instrument = .{},
    fx: []const Fx = &.{},
    /// Default MIDI key of a source made from this patch.
    key: u8 = 48,
};

pub const Error = error{ OutOfMemory, ParseZon, BadFormat, BadVersion, UnknownInstrument, UnknownFx, UnknownParam };

/// Parse and validate a patch document. Everything is allocated in `arena`.
pub fn parse(arena: std.mem.Allocator, src: []const u8) Error!Patch {
    const z = try arena.dupeZ(u8, src);
    const p = try std.zon.parse.fromSliceAlloc(Patch, arena, z, null, .{ .ignore_unknown_fields = true });
    try validate(p);
    return p;
}

pub fn validate(p: Patch) Error!void {
    if (!std.mem.eql(u8, p.format, format)) return error.BadFormat;
    if (p.version == 0 or p.version > version) return error.BadVersion;
    const ik = instrumentKind(p.instrument.kind) orelse return error.UnknownInstrument;
    for (p.instrument.params) |pr| if (paramIndex(P.fxKind(ik).?, pr.name) == null) return error.UnknownParam;
    for (p.fx) |fx| {
        const k = fxKind(fx.kind) orelse return error.UnknownFx;
        for (fx.params) |pr| if (paramIndex(P.fxKind(k).?, pr.name) == null) return error.UnknownParam;
    }
}

/// Write a patch as ZON (the panel's file format).
pub fn write(p: Patch, w: *std.Io.Writer) !void {
    try std.zon.stringify.serialize(p, .{}, w);
    try w.writeByte('\n');
}

pub fn instrumentKind(name: []const u8) ?P.DeviceKind {
    const k = std.meta.stringToEnum(P.DeviceKind, name) orelse return null;
    return if (P.isInstrumentKind(k)) k else null;
}

pub fn fxKind(name: []const u8) ?P.DeviceKind {
    const k = std.meta.stringToEnum(P.DeviceKind, name) orelse return null;
    return switch (k) {
        .compressor, .delay, .saturator, .limiter, .multiband, .reverb, .width => k,
        else => null,
    };
}

pub fn paramIndex(k: F.Kind, name: []const u8) ?u32 {
    for (F.specs(k), 0..) |sp, i| if (std.ascii.eqlIgnoreCase(sp.name, name)) return @intCast(i);
    return null;
}

/// FNV-style fingerprint (a patch applied to an output is re-applied when it changes).
pub fn hash(p: Patch) u64 {
    var h = std.hash.Wyhash.init(0xca1d);
    h.update(p.instrument.kind);
    h.update(p.instrument.preset);
    for (p.instrument.params) |pr| {
        h.update(pr.name);
        h.update(std.mem.asBytes(&pr.value));
    }
    for (p.fx) |fx| {
        h.update(fx.kind);
        h.update(std.mem.asBytes(&fx.bypass));
        for (fx.params) |pr| {
            h.update(pr.name);
            h.update(std.mem.asBytes(&pr.value));
        }
    }
    return h.final();
}

// ------------------------------------------------------------------ stub panel

/// The stub panel's ingredients: each nudges the brew and picks genome / FX traits. The real
/// panel reads `ingredients/*.zon`; these ids are placeholders that keep the contract testable.
pub const Ingredient = struct {
    id: []const u8,
    /// brew nudges
    chaos: f32 = 0,
    ether: f32 = 0,
    grind: f32 = 0,
    heat: f32 = 0,
    /// genome seed contribution
    seed: u32,
    /// adds this FX (empty = none)
    fx: []const u8 = "",
    drums: bool = false,
};

pub const ingredients = [_]Ingredient{
    .{ .id = "ember", .heat = 0.5, .chaos = 0.2, .seed = 412, .fx = "saturator" },
    .{ .id = "moss", .ether = -0.5, .grind = 0.3, .seed = 77 },
    .{ .id = "frost", .ether = 0.6, .seed = 3301, .fx = "reverb" },
    .{ .id = "quartz", .chaos = -0.6, .seed = 1234 },
    .{ .id = "spore", .chaos = 0.6, .grind = 0.4, .seed = 9001, .fx = "delay" },
    .{ .id = "bone", .ether = -0.3, .grind = 0.6, .seed = 640, .drums = true },
    .{ .id = "salt", .heat = 0.2, .seed = 55, .fx = "compressor" },
};

pub fn ingredient(id: []const u8) ?Ingredient {
    for (ingredients) |g| if (std.mem.eql(u8, g.id, id)) return g;
    return null;
}

/// Stub panel: ingredients → a patch, deterministic (same ingredients in the same order, same
/// patch). Specimen seeds come from the ingredient seeds; the brew position sets Morph, Mutate,
/// FM, Noise, Cutoff and the envelope; ingredients with an FX add it once. Any "bone" makes it a
/// drum kit. Unknown ids are ignored. Allocates in `arena`.
pub fn brew(arena: std.mem.Allocator, name: []const u8, ids: []const []const u8) !Patch {
    var b: Brew = .{};
    var seed_a: u32 = 1;
    var seed_b: u32 = 2;
    var drums = false;
    var fx: std.ArrayList(Fx) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;
    for (ids, 0..) |id, i| {
        const g = ingredient(id) orelse continue;
        try kept.append(arena, try arena.dupe(u8, g.id));
        b.order_chaos = std.math.clamp(b.order_chaos + g.chaos, -1, 1);
        b.earth_ether = std.math.clamp(b.earth_ether + g.ether, -1, 1);
        b.grind = std.math.clamp(b.grind + g.grind, 0, 1);
        b.heat = std.math.clamp(b.heat + g.heat, 0, 1);
        if (i % 2 == 0) seed_a = (seed_a *% 31 +% g.seed) % 10000 else seed_b = (seed_b *% 37 +% g.seed) % 10000;
        drums = drums or g.drums;
        if (g.fx.len > 0) {
            var dup = false;
            for (fx.items) |f| dup = dup or std.mem.eql(u8, f.kind, g.fx);
            if (!dup) try fx.append(arena, .{ .kind = g.fx, .params = try fxParams(arena, g.fx, b) });
        }
    }
    const chaos = (b.order_chaos + 1) / 2; // 0..1
    const ether = (b.earth_ether + 1) / 2;
    var inst: Instrument = .{};
    if (drums) {
        inst = .{ .kind = "drums", .preset = "Alien Kit", .params = try arena.dupe(Param, &.{.{ .name = "Volume", .value = -4 }}) };
    } else {
        inst = .{ .kind = "specimen", .params = try arena.dupe(Param, &.{
            .{ .name = "Seed A", .value = @floatFromInt(seed_a) },
            .{ .name = "Seed B", .value = @floatFromInt(seed_b) },
            .{ .name = "Morph", .value = ether },
            .{ .name = "Mutate", .value = chaos * 0.8 },
            .{ .name = "FM", .value = 0.2 + 0.6 * b.heat },
            .{ .name = "Noise", .value = 0.1 + 0.5 * chaos * b.grind },
            .{ .name = "Cutoff", .value = 600 * std.math.pow(f32, 20, ether) },
            .{ .name = "Attack", .value = 2 + 60 * ether },
            .{ .name = "Decay", .value = 200 + 800 * (1 - b.grind) },
            .{ .name = "Volume", .value = -9 },
        }) };
    }
    const hue: u32 = @intFromFloat(@round(chaos * 255));
    return .{
        .name = try arena.dupe(u8, name),
        .color = (hue << 16) | (@as(u32, @intFromFloat(@round(ether * 200 + 40))) << 8) | 0x48,
        .ingredients = kept.items,
        .brew = b,
        .instrument = inst,
        .fx = fx.items,
        .key = if (drums) 36 else 48,
    };
}

fn fxParams(arena: std.mem.Allocator, kind: []const u8, b: Brew) ![]const Param {
    if (std.mem.eql(u8, kind, "reverb")) return arena.dupe(Param, &.{ .{ .name = "Space", .value = 1.2 + 3 * (b.earth_ether + 1) / 2 }, .{ .name = "Mix", .value = 0.3 } });
    if (std.mem.eql(u8, kind, "delay")) return arena.dupe(Param, &.{ .{ .name = "Feedback", .value = 0.4 }, .{ .name = "Mix", .value = 0.25 } });
    if (std.mem.eql(u8, kind, "saturator")) return arena.dupe(Param, &.{.{ .name = "Mix", .value = 0.5 + 0.5 * b.heat }});
    return &.{};
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "patch: ZON round trip through the contract; validation" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const p = try brew(ar, "Ember Frost", &.{ "ember", "frost", "nonsense" });
    try testing.expectEqual(@as(usize, 2), p.ingredients.len);
    try testing.expectEqualStrings("specimen", p.instrument.kind);
    try testing.expectEqual(@as(usize, 2), p.fx.len);
    try validate(p);
    var buf: std.Io.Writer.Allocating = .init(ar);
    try write(p, &buf.writer);
    const q = try parse(ar, buf.written());
    try testing.expectEqual(hash(p), hash(q));
    try testing.expectEqualStrings("Ember Frost", q.name);
    // deterministic
    const p2 = try brew(ar, "Ember Frost", &.{ "ember", "frost" });
    try testing.expectEqual(hash(p), hash(p2));
    // order matters (the panel is a recipe)
    const p3 = try brew(ar, "x", &.{ "frost", "ember" });
    try testing.expect(hash(p) != hash(p3));
    // bone → drums with the factory kit
    const d = try brew(ar, "Bones", &.{"bone"});
    try testing.expectEqualStrings("drums", d.instrument.kind);
    try testing.expectEqualStrings("Alien Kit", d.instrument.preset);
    // a document written by hand (the panel side), unknown fields ignored
    const hand =
        \\.{ .format = "3daw-patch", .version = 1, .name = "Hand", .future_field = 3,
        \\   .instrument = .{ .kind = "specimen", .params = .{ .{ .name = "Seed A", .value = 9 }, .{ .name = "cutoff", .value = 900 } } },
        \\   .fx = .{ .{ .kind = "reverb", .params = .{ .{ .name = "Mix", .value = 0.5 } } } } }
    ;
    const h = try parse(ar, hand);
    try testing.expectEqual(@as(usize, 1), h.fx.len);
    try testing.expectError(error.UnknownParam, parse(ar, ".{ .format = \"3daw-patch\", .instrument = .{ .params = .{ .{ .name = \"Nope\", .value = 1 } } } }"));
    try testing.expectError(error.BadFormat, parse(ar, ".{ .format = \"other\" }"));
    try testing.expectError(error.UnknownFx, parse(ar, ".{ .fx = .{ .{ .kind = \"eq\" } } }"));
    try testing.expectError(error.BadVersion, parse(ar, ".{ .version = 99 }"));
}
