//! D65/D78 Alien Studio in the app: the Aero half of the look (living backdrop, glass areas,
//! soft shadows, gel keys) and the workspace's own editors:
//!
//!   * `organism`  a synth editor you grow: the selected track's instrument plug-in is the seed;
//!                 its parameter vector is the genome; Grow breeds mutated children (spread),
//!                 clicking a specimen applies it to the plug-in, B + Morph blends two, Keep /
//!                 Prune / Replant manage the colony. Specimens are liquid orbs rising in
//!                 generations (board 3 + 7, docs/alien-studio/README.md).
//!   * `orbs`      sample orbs: every audio file of the project as a glass sphere (loudness =
//!                 fill, spectrum = strata, transients = bubbles, length = tick ring, centroid =
//!                 core glow) — from the import-time summaries (D49), so they cost no analysis.
//!
//! Everything here is drawn only when the theme asks for it (`look.aeroOn()`), except the two
//! editors, which work in every theme (orbs fall back to the flat look outside Alien Studio).
//! Motion: `anim.zig` (life time frozen unless Motion = On and the theme allows it).
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const lk = @import("look.zig");
const anim = @import("anim.zig");
const T = @import("types.zig");
const vw = @import("view.zig");
const av = @import("areas_view.zig");
const at = @import("area_tree.zig");

const View = vw.View;
const Rect = draw.Rect;
const Rgba = tk.Rgba;
const hex = tk.parseHex;
const Id = core.Id;

/// Liquid colours of the theme (board 5): aqua, leaf, sky, xeno, uv, amber, bio, coral.
pub const hues = [_][]const u8{ "#2fe6d6", "#86e05a", "#4fb8ff", "#ff4fd8", "#8a6bff", "#ffb23a", "#b4ff39", "#ff6b7a" };
pub fn hue(i: usize) Rgba {
    return hex(hues[i % hues.len]);
}

// ------------------------------------------------------------------ state

pub const max_spec = 40;
pub const max_genes = 128;

pub const Specimen = struct {
    genome: [max_genes]f32 = @splat(0),
    parent: i16 = -1,
    gen: u8 = 0,
    keep: bool = false,
    /// Life-clock time of birth (growth spring starts here).
    born: f32 = 0,
    size: anim.Spring = .{},
};

pub const Gene = struct { id: u32, steps: u32, name: [24]u8 = undefined, name_len: u8 = 0 };

pub const Organism = struct {
    /// The instrument device the colony belongs to (0 = none yet; `demo` = no plug-in).
    dev: Id = 0,
    demo: bool = false,
    genes: [max_genes]Gene = undefined,
    n_genes: u16 = 0,
    specs: [max_spec]Specimen = undefined,
    n: u16 = 0,
    sel: u16 = 0,
    b: ?u16 = null,
    morph: f32 = 0,
    spread: f32 = 0.22,
    seed: u64 = 0x5eed_a11e,
    /// Morph slider drag in progress.
    dragging_morph: bool = false,
    /// Last genome sent to the plug-in (only changed genes are sent again).
    sent: [max_genes]f32 = @splat(-1),

    fn rand(o: *Organism) f32 {
        o.seed = o.seed *% 6364136223846793005 +% 1442695040888963407;
        return @as(f32, @floatFromInt(o.seed >> 40)) / @as(f32, @floatFromInt(@as(u64, 1) << 24));
    }

    /// Breed `k` children of the selected specimen (mutation: ± spread on continuous genes,
    /// a flip to a random step with probability spread/2 on stepped genes).
    pub fn grow(o: *Organism, k: usize, now: f32) void {
        if (o.n == 0) return;
        const p = o.specs[o.sel];
        var made: usize = 0;
        while (made < k and o.n < max_spec) : (made += 1) {
            var c: Specimen = .{ .parent = @intCast(o.sel), .gen = p.gen +| 1, .born = now + @as(f32, @floatFromInt(made)) * 0.04 };
            for (0..o.n_genes) |g| {
                const st = o.genes[g].steps;
                var x = p.genome[g];
                if (st >= 2) {
                    if (o.rand() < o.spread * 0.5) x = @as(f32, @floatFromInt(@as(u32, @intFromFloat(o.rand() * @as(f32, @floatFromInt(st))))) ) / @as(f32, @floatFromInt(st - 1));
                } else x += (o.rand() * 2 - 1) * o.spread * (0.4 + o.rand() * 0.6);
                c.genome[g] = std.math.clamp(x, 0, 1);
            }
            o.specs[o.n] = c;
            o.n += 1;
        }
    }

    /// Drop every specimen that is not kept, not NOW / B and not an ancestor of them.
    pub fn prune(o: *Organism) void {
        var live: [max_spec]bool = @splat(false);
        for (0..o.n) |i| if (o.specs[i].keep) mark(o, &live, @intCast(i));
        mark(o, &live, o.sel);
        if (o.b) |b| mark(o, &live, b);
        var map: [max_spec]i16 = @splat(-1);
        var n: u16 = 0;
        for (0..o.n) |i| if (live[i]) {
            map[i] = @intCast(n);
            o.specs[n] = o.specs[i];
            n += 1;
        };
        for (o.specs[0..n]) |*s| s.parent = if (s.parent >= 0) map[@intCast(s.parent)] else -1;
        o.sel = @intCast(map[o.sel]);
        if (o.b) |b| o.b = if (map[b] >= 0) @intCast(map[b]) else null;
        o.n = n;
    }
    fn mark(o: *const Organism, live: *[max_spec]bool, start: u16) void {
        var i: i16 = @intCast(start);
        while (i >= 0) : (i = o.specs[@intCast(i)].parent) live[@intCast(i)] = true;
    }

    /// The selected specimen becomes the only one: the seed of a new colony.
    pub fn replant(o: *Organism) void {
        var s = o.specs[o.sel];
        s.parent = -1;
        s.gen = 0;
        s.keep = false;
        o.specs[0] = s;
        o.n = 1;
        o.sel = 0;
        o.b = null;
        o.morph = 0;
    }

    /// Genome actually sounding: NOW, or NOW → B at `morph` (stepped genes flip at 50 %).
    pub fn current(o: *const Organism, out: []f32) void {
        const a = &o.specs[o.sel].genome;
        for (0..o.n_genes) |g| {
            out[g] = a[g];
            if (o.b) |b| if (o.morph > 0) {
                const y = o.specs[b].genome[g];
                out[g] = if (o.genes[g].steps >= 2) (if (o.morph >= 0.5) y else a[g]) else a[g] + (y - a[g]) * o.morph;
            };
        }
    }
};

/// Per-media analysis for sample orbs (from the coarsest useful summary level, D49).
pub const MediaStats = struct {
    valid: bool = false,
    /// 0..1 (u8 summary scale).
    peak: f32 = 0,
    rms: f32 = 0,
    /// Mean spectral centroid on the 30 Hz–16 kHz log axis, 0..1.
    centroid: f32 = 0,
    /// Detected transients (RMS jumps).
    transients: u32 = 0,
    seconds: f32 = 0,
    /// Mean spectrum in 8 log bands, normalised to their sum.
    bands: [8]f32 = @splat(0),
};

/// Stats from one summary level (`words`: peak | rms << 8 | centroid << 16, …; `spectrum`: 16
/// words of 64 u8 log-frequency magnitudes per slice). Pure: tested below.
pub fn statsFromLevel(words: []const u32, spectrum: []const u32, frames: u64, sample_rate: f64) MediaStats {
    var s: MediaStats = .{};
    const n = words.len / 2;
    if (n == 0) return s;
    var rms_sum: f64 = 0;
    var cen_w: f64 = 0;
    var cen_sum: f64 = 0;
    var prev_rms: f32 = 0;
    var bands: [8]f64 = @splat(0);
    for (0..n) |i| {
        const w0 = words[i * 2];
        const pk: f32 = @floatFromInt(w0 & 0xff);
        const r: f32 = @floatFromInt((w0 >> 8) & 0xff);
        const c: f32 = @floatFromInt((w0 >> 16) & 0xff);
        s.peak = @max(s.peak, pk / 255);
        rms_sum += r;
        cen_sum += c * r;
        cen_w += r;
        if (r > prev_rms * 1.6 + 12) s.transients += 1;
        prev_rms = r * 0.7 + prev_rms * 0.3;
        if (spectrum.len >= (i + 1) * 16) for (0..64) |bin| {
            const word = spectrum[i * 16 + bin / 4];
            const m: f64 = @floatFromInt((word >> @intCast((bin % 4) * 8)) & 0xff);
            bands[bin / 8] += m;
        };
    }
    s.rms = @floatCast(rms_sum / @as(f64, @floatFromInt(n)) / 255);
    s.centroid = if (cen_w > 0) @floatCast(cen_sum / cen_w / 255) else 0;
    s.seconds = if (sample_rate > 0) @floatCast(@as(f64, @floatFromInt(frames)) / sample_rate) else 0;
    var tot: f64 = 0;
    for (bands) |b| tot += b;
    if (tot > 0) for (&s.bands, bands) |*o, b| {
        o.* = @floatCast(b / tot);
    };
    s.valid = true;
    return s;
}

pub const State = struct {
    org: Organism = .{},
    /// The organism grows a native instrument (genes = its params) — null: a plug-in or demo.
    native_kind: ?core.fx.Kind = null,
    /// Organism gestures (one undo step each for native edits).
    gesture: u64 = 0,
    /// Sample orb selected (media index in the project), hover spring per index.
    orb_sel: ?u32 = null,
    /// Theme restore when leaving a workspace that set its own look.
    restore: lk.Name = .{},
    restore_set: bool = false,
    last_ws: usize = std.math.maxInt(usize),
    /// Media analysis by media id (window.zig fills it while uploading summaries).
    media: std.AutoHashMapUnmanaged(core.MediaId, MediaStats) = .empty,
    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        s.media.deinit(gpa);
    }
};

// ------------------------------------------------------------------ backdrop + glass

fn lifeT(v: *const View) f32 {
    return v.anim.life(v.tok.look.aero.motion);
}

/// Behind everything: the sky-to-sea gradient, sunlit caustic light shafts, colorful iridescent rising bubbles.
pub fn emitBackdrop(v: *View, e: *draw.Emitter, full: Rect) void {
    const l = &v.tok.look;
    if (!l.aeroOn()) return;
    const prev_bubbles = e.aero_bubbles;
    e.aero_bubbles = false;
    defer e.aero_bubbles = prev_bubbles;
    const a = &l.aero;
    const strips: usize = 40;
    const sh = full.h / @as(f32, @floatFromInt(strips));
    for (0..strips) |k| {
        const q = (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(strips));
        const c = if (q < 0.5) tk.mix(a.sky[0], a.sky[1], q * 2) else tk.mix(a.sky[1], a.sky[2], (q - 0.5) * 2);
        e.rect(.{ .x = full.x, .y = full.y + @as(f32, @floatFromInt(k)) * sh, .w = full.w, .h = sh + 1 }, c, 0, full);
    }
    const t = lifeT(v);
    // Sunlit tropical caustic horizon glow & colorful water light shafts
    if (a.shafts > 0) {
        const n_sh: usize = 7;
        const shaft_cols = [_]Rgba{ hex("#ffffff"), hex("#7cf5ff"), hex("#c2ff70"), hex("#ffffff"), hex("#7ce8ff"), hex("#ff9ff0"), hex("#b8ff9a") };
        for (0..n_sh) |k| {
            const kf: f32 = @floatFromInt(k);
            const x = full.x + full.w * (0.06 + kf * 0.14) + @sin(t * 0.19 + kf * 1.1) * 22;
            const w = full.w * 0.042 + @as(f32, @floatFromInt(k % 3)) * 12;
            const col = if (l.aero.backdrop == .abyss) (if (k % 2 == 0) hex("#4dffd0") else hex("#9c6bff")) else shaft_cols[k % shaft_cols.len];
            const k_al: f32 = if (l.aero.backdrop == .abyss) 64 else 48;
            const al: u8 = @intFromFloat(std.math.clamp(a.shafts * k_al, 0, 255));
            e.vfade(.{ .x = x, .y = full.y, .w = w, .h = full.h * 0.88 }, tk.withAlpha(col, al), 0, full);
        }
    }
    if (a.floaters > 0) {
        // Colorful iridescent Frutiger Aero soap/water bubbles + gentle drifting bokeh orbs
        const bubble_cols = [_]Rgba{ hex("#e8fbff"), hex("#7cf5ff"), hex("#a8ff78"), hex("#80d8ff"), hex("#ffb3f2"), hex("#ffe680"), hex("#c4b5ff") };
        const n: usize = @intFromFloat(@min(160, a.floaters * full.w * full.h / 1e6));
        var seed: u32 = 0x9e3779b9;
        for (0..n) |k| {
            seed = seed *% 1664525 +% 1013904223;
            const r1: f32 = @as(f32, @floatFromInt(seed >> 8)) / 16777216.0;
            seed = seed *% 1664525 +% 1013904223;
            const r2: f32 = @as(f32, @floatFromInt(seed >> 8)) / 16777216.0;
            seed = seed *% 1664525 +% 1013904223;
            const r3: f32 = @as(f32, @floatFromInt(seed >> 8)) / 16777216.0;
            const rad = 3 + r3 * r3 * 22;
            const speed = 7 + (1 - r3) * 20; // small bubbles rise faster
            const span = full.h + 64;
            const y = full.y + full.h + 32 - @mod(r2 * span + t * speed, span);
            const x = full.x + r1 * full.w + @sin(t * 0.65 + @as(f32, @floatFromInt(k)) * 0.9) * (6 + r3 * 10);
            const tint = bubble_cols[k % bubble_cols.len];
            const al: u8 = if (rad > 14) 175 else 145;
            prim.shape(e, .{ .x = x - rad, .y = y - rad, .w = 2 * rad, .h = 2 * rad }, tk.withAlpha(tint, al), .{ .corner = @splat(.round), .size = @splat(rad), .material = .bubble, .mat = 1 }, full);
        }
    }
}

/// Glass panel (with its soft shadow) under one area rect.
pub fn glassPanel(e: *draw.Emitter, l: *const lk.Look, r0: Rect, capsule: bool, clip: Rect) void {
    const a = &l.aero;
    const g = a.gutter * 0.5;
    const r = Rect{ .x = r0.x + g, .y = r0.y + g, .w = @max(0, r0.w - 2 * g), .h = @max(0, r0.h - 2 * g) };
    if (r.w < 4 or r.h < 4) return;
    const rad = if (capsule) r.h / 2 else @min(a.radius, r.h / 2);
    if (a.shadow_blur > 0) prim.shape(e, .{ .x = r.x, .y = r.y + a.shadow_blur * 0.35, .w = r.w, .h = r.h }, a.shadow, .{ .corner = @splat(.round), .size = @splat(rad), .material = .shadow, .glow = a.shadow_blur }, clip);
    prim.shape(e, r, a.glass_tint, .{ .corner = @splat(.round), .size = @splat(rad), .material = .glass, .mat = a.glass }, clip);
}

/// Glass under every shown area and bar of the tree (before the editors draw over it).
pub fn emitGlass(v: *View, e: *draw.Emitter) void {
    const l = &v.tok.look;
    if (!l.aeroOn() or l.aero.glass <= 0) return;
    var s: at.Solution = .{};
    av.solve(v, &s);
    const t = av.tree(v);
    const full = Rect{ .w = v.w, .h = v.h };
    for (t.nodes[0..t.n_nodes], 0..) |*n, ii| {
        const i: u16 = @intCast(ii);
        if (!n.live or n.isSplit() or !s.shown[i] or t.floatOf(i) != null) continue;
        const r = s.rect[i];
        if (r.x >= at.virt_base) continue; // detached windows draw their own
        glassPanel(e, l, r, n.kind == .bar and n.editor == .control_bar and r.h <= 48, full);
    }
}

/// Gel key (Aero buttons): glossy capsule, lit when on.
pub fn gelKey(v: *View, e: *draw.Emitter, r: Rect, label: []const u8, on: bool, on_color: Rgba, clip: Rect) void {
    const t = &v.tok;
    const base = if (on) on_color else tk.withAlpha(hex("#e9f6ff"), 210);
    prim.shape(e, r, base, .{ .corner = @splat(.round), .size = @splat(r.h / 2), .material = .gel, .mat = 1 }, clip);
    prim.shape(e, r, tk.withAlpha(hex("#003060"), 70), .{ .corner = @splat(.round), .size = @splat(r.h / 2), .stroke = 1 }, clip);
    const lw = e.measure(.micro, label);
    const ink = if (on) @import("skin.zig").onColor(on_color) else hex("#0b2a40");
    _ = t;
    e.text(.micro, label, r.x + (r.w - lw) / 2, r.y + r.h / 2 + 3.5, ink, clip);
}

// ------------------------------------------------------------------ organism editor

/// The instrument the organism grows: the selected device if it is a plug-in, else the first
/// plug-in on the selected track, else the first plug-in in the project.
/// A plug-in or a native instrument (docs/instruments.md: the specimen synth is the native seed).
fn growable(k: core.project.DeviceKind) bool {
    return k == .plugin or core.project.isInstrumentKind(k);
}

fn instrument(v: *const View, p: *const core.Project) ?Id {
    if (v.sel_device) |d| if (p.findDevice(d)) |loc| {
        if (growable(p.tracks.items[loc.track].devices.items[loc.device].kind)) return d;
    };
    if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| {
        for (p.tracks.items[ti].devices.items) |*d| if (growable(d.kind)) return d.id;
    };
    for (p.tracks.items) |*tr| for (tr.devices.items) |*d| if (growable(d.kind)) return d.id;
    return null;
}

/// The native instrument device `id`, if it is one.
fn nativeDev(p: *const core.Project, id: Id) ?*const core.Device {
    const loc = p.findDevice(id) orelse return null;
    const d = &p.tracks.items[loc.track].devices.items[loc.device];
    return if (core.project.isInstrumentKind(d.kind)) d else null;
}

/// At most this many genes per organism (sound-shaping ones first).
pub const gene_budget = 64;

pub const GeneClass = enum { sound, other, locked };

/// Which plug-in parameters may mutate (README §3: musical ranges, default locks). Locked:
/// level/bypass/routing/voice-management/scene switches and unassigned macros — a mutation there
/// is loud, silent or structural, never a new timbre.
pub fn geneClass(name: []const u8) GeneClass {
    const locked = [_][]const u8{ "volume", "bypass", "disable", "polyphon", "voices", "scene", "split", "active", "send", "return", "midi", "channel", "tuning", "master", "output", "global", "mute", "solo", "program", "preset", "octave", "bend", "play mode", "velocity", "keytrack", "panic", "transpose" };
    for (locked) |w| if (std.ascii.indexOfIgnoreCase(name, w) != null) return .locked;
    if (std.mem.endsWith(u8, name, ": -") or std.mem.endsWith(u8, name, ":-")) return .locked;
    const sound = [_][]const u8{ "osc", "wave", "shape", "filter", "cutoff", "freq", "reso", "env", "attack", "decay", "sustain", "release", "lfo", "rate", "depth", "amount", "detune", "pitch", "drive", "noise", "fm", "unison", "width", "feedback", "morph", "timbre", "tone", "warp", "sync", "ring", "mod", "spread", "harmon", "formant", "grain", "position" };
    for (sound) |w| if (std.ascii.indexOfIgnoreCase(name, w) != null) return .sound;
    return .other;
}

fn seedFrom(v: *View, p: *const core.Project) void {
    const o = &v.aero.org;
    const dev = instrument(v, p);
    const want: Id = dev orelse 0;
    if (o.n > 0 and o.dev == want and (dev != null) != o.demo) return;
    o.* = .{ .dev = want, .seed = o.seed };
    v.aero.native_kind = null;
    // a native instrument: its params are the genome (normalised), seeds and choices stepped
    if (dev) |d| if (nativeDev(p, d)) |nd| {
        const ss = core.fx.specs(core.project.fxKind(nd.kind).?);
        var spec: Specimen = .{};
        var g: u16 = 0;
        for (ss, 0..) |sp, i| {
            if (g >= gene_budget) break;
            // D142: the Specimen Lab's own controls (branches, DNA, stars) are not bred here
            if (nd.kind == .specimen and i >= core.fx.specimen.n_classic) break;
            if (nd.kind == .station and !(sp.automatable and core.station.inUse(&nd.fx, i))) continue;
            const vol = std.mem.eql(u8, sp.name, "Volume") or std.mem.eql(u8, sp.name, "Voices");
            if (vol) continue; // mutating the level or the voice count is not a sound change
            var gene: Gene = .{ .id = @intCast(i), .steps = switch (sp.scale) {
                .choice => @intCast(sp.choices.len),
                .toggle => 2,
                else => if (std.mem.startsWith(u8, sp.name, "Seed")) 64 else 0,
            } };
            gene.name_len = @intCast(@min(sp.name.len, gene.name.len));
            @memcpy(gene.name[0..gene.name_len], sp.name[0..gene.name_len]);
            o.genes[g] = gene;
            // seeds: 64 steps over 0..63 (a new step = a new specimen)
            spec.genome[g] = if (gene.steps == 64) std.math.clamp(nd.fx[i] / 63, 0, 1) else core.fx.toNorm(sp, nd.fx[i]);
            o.sent[g] = spec.genome[g];
            g += 1;
        }
        o.n_genes = g;
        o.specs[0] = spec;
        o.n = 1;
        v.aero.native_kind = core.project.fxKind(nd.kind);
        return;
    };
    if (dev) |d| if (v.plugin_params) |pp| {
        const n = pp.count(pp.ctx, d);
        var spec: Specimen = .{};
        var g: u16 = 0;
        // two passes: sound-shaping parameters first, then anything else that is safe to mutate
        for (0..2) |pass| for (0..n) |i| {
            if (g >= gene_budget) break;
            const prm = pp.get(pp.ctx, d, @intCast(i)) orelse continue;
            const cls = geneClass(prm.name);
            if (cls == .locked or (pass == 0) != (cls == .sound)) continue;
            var gene: Gene = .{ .id = prm.id, .steps = prm.steps };
            gene.name_len = @intCast(@min(prm.name.len, gene.name.len));
            @memcpy(gene.name[0..gene.name_len], prm.name[0..gene.name_len]);
            o.genes[g] = gene;
            spec.genome[g] = prm.value;
            o.sent[g] = prm.value;
            g += 1;
        };
        if (g > 0) {
            o.n_genes = g;
            o.specs[0] = spec;
            o.n = 1;
            return;
        }
    };
    // No instrument plug-in: a demo colony (nothing is sent anywhere).
    o.demo = true;
    o.dev = 0;
    const names = [_][]const u8{ "Osc shape", "Osc detune", "Osc mix", "Noise", "Cutoff", "Resonance", "Drive", "Env attack", "Env decay", "Env sustain", "Env release", "LFO rate", "LFO depth", "Motion", "Chorus", "Delay", "Space", "Width", "Glide", "Tone" };
    var spec: Specimen = .{};
    for (names, 0..) |nm, i| {
        var gene: Gene = .{ .id = @intCast(i), .steps = 0 };
        gene.name_len = @intCast(nm.len);
        @memcpy(gene.name[0..nm.len], nm);
        o.genes[i] = gene;
        spec.genome[i] = 0.25 + 0.5 * @as(f32, @floatFromInt((i * 37) % 11)) / 10;
    }
    o.n_genes = names.len;
    o.specs[0] = spec;
    o.n = 1;
    // a grown demo colony so the editor shows what it does
    o.grow(5, 0);
    o.sel = 2;
    o.grow(4, 0);
    o.sel = 7;
    o.grow(3, 0);
    o.b = 4;
    o.specs[3].keep = true;
    o.morph = 0.38;
}

/// Send the sounding genome to the plug-in (D51: every plug-in parameter is a target). Only
/// genes that changed since the last send go out (one parameter change each), so a morph drag
/// stays well inside the host's parameter queue.
fn applyGenome(v: *View) void {
    const o = &v.aero.org;
    if (o.demo or o.dev == 0) return;
    var g: [max_genes]f32 = undefined;
    o.current(&g);
    const native = v.aero.native_kind;
    for (0..o.n_genes) |i| {
        if (@abs(g[i] - o.sent[i]) < 1e-4) continue;
        o.sent[i] = g[i];
        if (native) |nk| {
            // native instrument: one set_fx_param per changed gene, one undo step per gesture
            const ss = core.fx.specs(nk);
            const sp = ss[o.genes[i].id];
            const real = if (o.genes[i].steps == 64) @round(g[i] * 63) else core.fx.fromNorm(sp, g[i]);
            v.edit(.{ .set_fx_param = .{ .device = o.dev, .param = o.genes[i].id, .value = real } }, v.dragKey(78, o.dev ^ v.aero.gesture));
        } else v.req(.{ .plugin_param = .{ .device = o.dev, .param = o.genes[i].id, .value = g[i], .gesture = .change } });
    }
}

/// Specimen colour: the direction it mutated away from the seed (two fixed projections of the
/// genome difference → an angle on the liquid hue wheel). Siblings differ, lineages keep a hue,
/// the seed is aqua; a bigger jump mixes in white.
pub fn specColor(o: *const Organism, i: usize) Rgba {
    if (i == 0 or o.n_genes == 0) return hue(0);
    var x: f32 = 0;
    var y: f32 = 0;
    var mag: f32 = 0;
    for (0..o.n_genes) |g| {
        const d = o.specs[i].genome[g] - o.specs[0].genome[g];
        const gf: f32 = @floatFromInt(g);
        x += d * @sin(gf * 12.9898 + 1.3);
        y += d * @sin(gf * 78.233 + 4.1);
        mag += @abs(d);
    }
    if (@abs(x) + @abs(y) < 1e-6) return hue(0);
    const ang = std.math.atan2(y, x); // −π..π
    const f = (ang / std.math.tau + 0.5) * @as(f32, @floatFromInt(hues.len));
    const k: usize = @intFromFloat(@floor(f));
    const c = tk.mix(hue(k), hue(k + 1), f - @floor(f));
    return tk.mix(c, hex("#ffffff"), std.math.clamp(mag / @as(f32, @floatFromInt(o.n_genes)) * 1.5 - 0.1, 0, 0.35));
}

fn specLevel(o: *const Organism, i: usize) f32 {
    var m: f32 = 0;
    for (0..o.n_genes) |g| m += o.specs[i].genome[g];
    return 0.3 + 0.55 * m / @as(f32, @floatFromInt(@max(1, o.n_genes)));
}

fn specSwirl(o: *const Organism, i: usize) f32 {
    if (i == 0 or o.specs[i].parent < 0) return 0.1;
    const p = &o.specs[@intCast(o.specs[i].parent)];
    var d: f32 = 0;
    for (0..o.n_genes) |g| d += @abs(o.specs[i].genome[g] - p.genome[g]);
    return std.math.clamp(d / @as(f32, @floatFromInt(@max(1, o.n_genes))) * 6, 0.05, 1);
}

pub const OrgLayout = struct {
    pond: Rect,
    genome: Rect,
    bar: Rect,
    pos: [max_spec][2]f32 = undefined,
    rad: [max_spec]f32 = undefined,
};

pub fn orgLayout(v: *const View, r: Rect) OrgLayout {
    const o = &v.aero.org;
    const bar_h: f32 = 34;
    const gw: f32 = if (r.w > 620) @min(280, r.w * 0.3) else 0;
    var L: OrgLayout = .{
        .pond = .{ .x = r.x + 6, .y = r.y + 4, .w = r.w - gw - 12, .h = @max(0, r.h - bar_h - 8) },
        .genome = .{ .x = r.x + r.w - gw - 2, .y = r.y + 4, .w = gw - 4, .h = @max(0, r.h - bar_h - 8) },
        .bar = .{ .x = r.x + 6, .y = r.y + r.h - bar_h, .w = r.w - 12, .h = bar_h - 4 },
    };
    var max_gen: u8 = 0;
    for (o.specs[0..o.n]) |s| max_gen = @max(max_gen, s.gen);
    const rows: f32 = @floatFromInt(@as(u32, max_gen) + 1);
    const base = L.pond.y + L.pond.h - 34;
    const row_h = @min(84, (L.pond.h - 70) / @max(1, rows - 1 + 0.6));
    // x: per generation, children spread evenly, ordered by parent position
    var order: [max_spec]u16 = undefined;
    for (0..@as(usize, max_gen) + 1) |gi| {
        var k: usize = 0;
        for (0..o.n) |i| if (o.specs[i].gen == gi) {
            order[k] = @intCast(i);
            k += 1;
        };
        // sort by parent x (insertion sort; ≤ 40)
        var a: usize = 1;
        while (a < k) : (a += 1) {
            var b = a;
            while (b > 0 and parentX(&L, o, order[b - 1]) > parentX(&L, o, order[b])) : (b -= 1) std.mem.swap(u16, &order[b - 1], &order[b]);
        }
        const kf: f32 = @floatFromInt(k);
        for (order[0..k], 0..) |idx, j| {
            const jf: f32 = @floatFromInt(j);
            const x = if (gi == 0) L.pond.x + L.pond.w / 2 else L.pond.x + 40 + (L.pond.w - 80) * (jf + 0.5) / kf;
            L.pos[idx] = .{ x, base - @as(f32, @floatFromInt(gi)) * row_h };
            // D96: a short or narrow pond packs the rows and columns closer than the orbs were
            // wide (they overlapped at 560 pt tall): the radius fits half a row and half a
            // column, but stays a 12 pt target
            const want: f32 = if (gi == 0) 22 else @max(10, 18 - @as(f32, @floatFromInt(gi)) * 1.5);
            const col_w = if (gi == 0) L.pond.w else (L.pond.w - 80) / kf;
            const fit = @min(if (rows > 1) row_h * 0.48 else want, col_w * 0.48);
            L.rad[idx] = @max(6, @min(want, fit));
        }
    }
    return L;
}
fn parentX(L: *const OrgLayout, o: *const Organism, i: u16) f32 {
    const p = o.specs[i].parent;
    return if (p >= 0) L.pos[@intCast(p)][0] + @as(f32, @floatFromInt(i)) * 0.001 else 0;
}

const actions = [_][]const u8{ "Grow 6", "Keep", "Set B", "Prune", "Replant" };

pub fn barRects(L: *const OrgLayout, out: *[actions.len + 2]Rect) void {
    // polish-3: in a narrow Organism area (Alien Studio at 1024 pt: 412 pt) the row overflowed and
    // the motion chip covered Replant and the morph slider. Narrow: the chip compacts, then the
    // buttons shrink (to 75 %), and below that the chip gives way (motion still follows the look).
    const widths = [_]f32{ 76, 54, 56, 58, 66 };
    var sum: f32 = 0;
    for (widths) |w| sum += w;
    const gaps: f32 = 6 * @as(f32, @floatFromInt(widths.len));
    const slider_min: f32 = 60 + 10;
    var chip_w: f32 = if (L.bar.w >= sum + gaps + slider_min + 8 + 100) 100 else 76;
    var f = @min(1, (L.bar.w - chip_w - 8 - slider_min - gaps) / sum);
    if (f < 0.75) {
        chip_w = 0;
        f = std.math.clamp((L.bar.w - slider_min - gaps) / sum, 0.5, 1);
    }
    var x = L.bar.x;
    for (widths, 0..) |w, k| {
        out[k] = .{ .x = x, .y = L.bar.y + 3, .w = @round(w * f), .h = 22 };
        x += out[k].w + 6;
    }
    const chip_gap: f32 = if (chip_w > 0) 8 else 0;
    out[actions.len] = .{ .x = x + 10, .y = L.bar.y + 8, .w = @max(60, L.bar.x + L.bar.w - x - 10 - chip_w - chip_gap), .h = 12 };
    out[actions.len + 1] = .{ .x = L.bar.x + L.bar.w - chip_w, .y = L.bar.y + 3, .w = chip_w, .h = if (chip_w > 0) 22 else 0 };
}

pub fn drawOrganism(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    _ = i;
    seedFrom(v, p);
    const o = &v.aero.org;
    const t = &v.tok;
    const l = &t.look;
    const aero = l.aeroOn();
    const life = lifeT(v);
    const springs = v.anim.springs(l.aero.motion);
    const L = orgLayout(v, r);
    // pond: water gradient (Aero) or a plain well
    if (aero) {
        const strips: usize = 16;
        const sh = L.pond.h / @as(f32, @floatFromInt(strips));
        for (0..strips) |k| {
            const q = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(strips - 1));
            const c = if (l.aero.backdrop == .abyss) tk.mix(hex("#0b2c4f"), hex("#020b18"), q) else tk.mix(hex("#7fd8f8"), hex("#06507f"), q);
            e.rect(.{ .x = L.pond.x, .y = L.pond.y + @as(f32, @floatFromInt(k)) * sh, .w = L.pond.w, .h = sh + 1 }, c, 0, L.pond);
        }
        prim.shape(e, L.pond, tk.withAlpha(hex("#ffffff"), 120), .{ .corner = @splat(.round), .size = @splat(10), .stroke = 1 }, r);
        // surface line
        e.rect(.{ .x = L.pond.x + 6, .y = L.pond.y + 14 + @sin(life) * 1.5, .w = L.pond.w - 12, .h = 1.5 }, tk.withAlpha(hex("#ffffff"), 170), 0, L.pond);
    } else e.rect(L.pond, l.display_well, t.radius_sm, r);
    v.node(.{ .orb_pond = 0 }, L.pond, r);
    liveOrb(v, e, p, &L, life);
    // generation rulers (terminal data: mono, never animated)
    var max_gen: u8 = 0;
    for (o.specs[0..o.n]) |s| max_gen = @max(max_gen, s.gen);
    var gb: [8]u8 = undefined;
    for (0..@as(usize, max_gen) + 1) |gi| {
        var y: f32 = 0;
        for (0..o.n) |k| if (o.specs[k].gen == gi) {
            y = L.pos[k][1];
            break;
        };
        e.rect(.{ .x = L.pond.x + 30, .y = y, .w = L.pond.w - 36, .h = 1 }, tk.withAlpha(hex("#ffffff"), 40), 0, L.pond);
        e.text(.micro, std.fmt.bufPrint(&gb, "G{d:0>2}", .{gi}) catch "", L.pond.x + 6, y + 3, tk.withAlpha(hex("#e8fbff"), 200), L.pond);
    }
    // veins parent → child
    for (0..o.n) |k| {
        const pi = o.specs[k].parent;
        if (pi < 0) continue;
        const a = L.pos[@intCast(pi)];
        const b = L.pos[k];
        const c = specColor(o, k);
        const grow = growth(v, o, k, life, springs);
        var px = a[0];
        var py = a[1];
        const segs: usize = 12;
        for (1..segs + 1) |sg| {
            const u = @as(f32, @floatFromInt(sg)) / @as(f32, @floatFromInt(segs)) * grow;
            // cubic: a → (a.x, a.y − h·.55) → (b.x, b.y + h·.6) → b
            const hh = a[1] - b[1];
            const x = cubic(a[0], a[0], b[0], b[0], u);
            const y = cubic(a[1], a[1] - hh * 0.55, b[1] + hh * 0.6, b[1], u);
            const wdt = @max(1.2, 4.0 - @as(f32, @floatFromInt(o.specs[k].gen)) * 0.5);
            e.segment(px, py, x, y, wdt + 3, tk.withAlpha(c, 50), L.pond);
            e.segment(px, py, x, y, wdt, tk.withAlpha(c, 220), L.pond);
            px = x;
            py = y;
        }
    }
    // morph thread NOW → B
    if (o.b) |b| {
        const a = L.pos[o.sel];
        const bb = L.pos[b];
        e.segment(a[0], a[1], bb[0], bb[1], 2, tk.withAlpha(hex("#ff4fd8"), 200), L.pond);
        const mx = a[0] + (bb[0] - a[0]) * o.morph;
        const my = a[1] + (bb[1] - a[1]) * o.morph;
        prim.orb(e, mx, my, 7, hex("#ffffff"), .{ .look = l.aero.orb, .level = 0.6, .time = life }, L.pond);
    }
    // the orbs
    const look: prim.OrbLook = if (aero) l.aero.orb else .flat;
    for (0..o.n) |k| {
        const pos = L.pos[k];
        const grow = growth(v, o, k, life, springs);
        if (grow <= 0.02) continue;
        const sel = k == o.sel;
        const target_scale: f32 = if (sel) 1.45 else if (std.meta.eql(v.hover, vw.Target{ .orb_spec = @intCast(k) })) 1.15 else 1;
        const sc = o.specs[k].size.step(target_scale, v.anim.dt, anim.SpringSpec.bouncy, springs);
        const rad = L.rad[k] * sc * @min(1, grow);
        const pidx: usize = if (o.specs[k].parent >= 0) @intCast(o.specs[k].parent) else k;
        const ox = L.pos[pidx][0];
        const x = if (o.specs[k].parent >= 0) ox + (pos[0] - ox) * @min(1, grow) else pos[0];
        const pyy = if (o.specs[k].parent >= 0) L.pos[@intCast(o.specs[k].parent)][1] else pos[1];
        const y = pyy + (pos[1] - pyy) * @min(1, grow);
        var lvl = specLevel(o, k);
        var bub: f32 = 0.1;
        if (sel) if (v.sel_track) |tid| if (p.trackIndex(tid)) |ti| if (ti < v.status.meters.len) {
            const m = v.status.meters[ti];
            const pk = @max(m.peak[0], m.peak[1]);
            if (pk > 1e-4) {
                lvl = std.math.clamp(0.25 + 0.7 * (1 + std.math.log10(pk) / 3), 0.1, 0.95);
                bub = 0.45;
            }
        };
        prim.orb(e, x, y, rad, specColor(o, k), .{
            .look = look,
            .level = lvl,
            .time = life + @as(f32, @floatFromInt(k)) * 1.7,
            .swirl = specSwirl(o, k),
            .bubbles = bub,
            .core = if (sel) tk.withAlpha(hex("#c9f75f"), 200) else null,
            .glow = if (look == .alien) 6 else 0,
        }, L.pond);
        if (sel) prim.shape(e, .{ .x = x - rad - 5, .y = y - rad - 5, .w = 2 * rad + 10, .h = 2 * rad + 10 }, hex("#ffffff"), .{ .corner = @splat(.round), .size = @splat(rad + 5), .stroke = 2, .glow = 4 }, L.pond);
        if (o.b != null and o.b.? == k) prim.shape(e, .{ .x = x - rad - 5, .y = y - rad - 5, .w = 2 * rad + 10, .h = 2 * rad + 10 }, hex("#ff4fd8"), .{ .corner = @splat(.round), .size = @splat(rad + 5), .stroke = 2, .glow = 4 }, L.pond);
        if (o.specs[k].keep) e.text(.micro, "*", x + rad - 2, y - rad + 6, hex("#ffffff"), L.pond);
        v.node(.{ .orb_spec = @intCast(k) }, .{ .x = x - rad, .y = y - rad, .w = 2 * rad, .h = 2 * rad }, L.pond);
    }
    // labels
    {
        var lb: [96]u8 = undefined;
        const src = if (o.demo) "demo colony: no instrument plug-in on the selected track (nothing is sent)" else "seed: the selected instrument";
        const s = std.fmt.bufPrint(&lb, "{s}  ·  {d} specimens  ·  {d} genes", .{ src, o.n, o.n_genes }) catch "";
        e.text(.micro, s, L.pond.x + 10, L.pond.y + L.pond.h - 10, tk.withAlpha(hex("#e8fbff"), 220), L.pond);
    }
    if (L.genome.w > 40) drawGenome(v, e, &L, r);
    // toolbar
    var br: [actions.len + 2]Rect = undefined;
    barRects(&L, &br);
    for (actions, 0..) |a, k| {
        const on = switch (k) {
            1 => o.specs[o.sel].keep,
            2 => o.b != null,
            else => k == 0,
        };
        const col = switch (k) {
            0 => hex("#9be23a"),
            1 => hex("#ffb23a"),
            2 => hex("#ff4fd8"),
            else => hex("#4fb8ff"),
        };
        if (aero) gelKey(v, e, br[k], a, on, col, r) else v.button(e, br[k], a, on, col, r);
        v.node(.{ .orb_act = @intCast(k) }, br[k], r);
    }
    // morph slider (liquid tube)
    const ms = br[actions.len];
    v.aero_morph_rect = ms;
    prim.shape(e, ms, tk.withAlpha(hex("#ffffff"), if (aero) 140 else 40), .{ .corner = @splat(.round), .size = @splat(ms.h / 2), .material = if (aero) .glass else .flat, .mat = 1 }, r);
    if (o.morph > 0) prim.shape(e, .{ .x = ms.x, .y = ms.y, .w = @max(ms.h, ms.w * o.morph), .h = ms.h }, hex("#ff4fd8"), .{ .corner = @splat(.round), .size = @splat(ms.h / 2), .material = if (aero) .gel else .flat, .mat = 1 }, r);
    var mb: [32]u8 = undefined;
    vw.textFit(e, .micro, std.fmt.bufPrint(&mb, "Morph A→B {d:.0}%", .{o.morph * 100}) catch "", ms.x + 6, ms.y + ms.h + 9, t.text_secondary, ms.w - 6, r);
    v.node(.{ .orb_act = actions.len }, .{ .x = ms.x, .y = ms.y - 5, .w = ms.w, .h = ms.h + 10 }, r);
    // motion chip
    const mc = br[actions.len + 1];
    if (mc.w <= 0) return;
    const mo = v.anim.motion();
    if (aero) gelKey(v, e, mc, mo.label(), mo == .on, hex("#b4ff39"), r) else v.button(e, mc, mo.label(), mo == .on, t.accent, r);
    v.node(.{ .orb_act = actions.len + 1 }, mc, r);
}

/// The sounding instrument's live orb (top right of the pond): engine readouts only — size =
/// output level, core colour = spectral centroid, swirl / tilt = LFO (specimen); the sampler and
/// drum rack show level only. Nothing to draw without a native instrument.
pub fn liveValues(v: *const View, p: *const core.Project) ?struct { dev: Id, level: f32, centroid: f32, lfo: f32, specimen: bool } {
    const o = &v.aero.org;
    if (o.demo or o.dev == 0) return null;
    const d = nativeDev(p, o.dev) orelse return null;
    var g: [3]f32 = .{ 0, 0, 0 };
    for (v.status.fx_gr) |x| if (x.dev == d.id) {
        g = x.gr;
    };
    const sp = d.kind == .specimen;
    return .{ .dev = d.id, .level = g[0], .centroid = if (sp) g[1] else 0, .lfo = if (sp) g[2] else 0, .specimen = sp };
}

fn liveOrb(v: *View, e: *draw.Emitter, p: *const core.Project, L: *const OrgLayout, life: f32) void {
    const lv = liveValues(v, p) orelse return;
    const l = &v.tok.look;
    const db = if (lv.level > 1e-5) 20 * std.math.log10(lv.level) else -100;
    const u = std.math.clamp((db + 60) / 60, 0, 1);
    const rad: f32 = 16 + 14 * u;
    const cx = L.pond.x + L.pond.w - 44;
    const cy = L.pond.y + 46;
    const ramp = [_][]const u8{ "#ff6b7a", "#ffb23a", "#86e05a", "#2fe6d6", "#4fb8ff", "#9ff3ff" };
    const cu: f32 = if (lv.centroid > 0) std.math.clamp(@log(lv.centroid / 60) / @log(@as(f32, 200)), 0, 1) else 0;
    prim.orb(e, cx, cy, rad, hue(4), .{
        .look = if (l.aeroOn()) l.aero.orb else .flat,
        .level = 0.2 + 0.75 * u,
        .time = life,
        .swirl = 0.5 + 0.5 * lv.lfo,
        .tilt = lv.lfo * 0.3,
        .core = tk.withAlpha(hex(ramp[@min(ramp.len - 1, @as(usize, @intFromFloat(cu * @as(f32, @floatFromInt(ramp.len)))))]), @intFromFloat(60 + 190 * u)),
        .glow = if (l.aero.orb == .alien) 5 else 0,
    }, L.pond);
    var b: [48]u8 = undefined;
    const txt = if (lv.specimen) std.fmt.bufPrint(&b, "LIVE {d:.0} dB {d:.0} Hz", .{ @max(-99, db), lv.centroid }) catch "" else std.fmt.bufPrint(&b, "LIVE {d:.0} dB", .{@max(-99, db)}) catch "";
    e.text(.micro, txt, cx - 58, cy + rad + 14, tk.withAlpha(hex("#e8fbff"), 220), L.pond);
}

fn cubic(a: f32, b: f32, c: f32, d: f32, u: f32) f32 {
    const m = 1 - u;
    return m * m * m * a + 3 * m * m * u * b + 3 * m * u * u * c + u * u * u * d;
}

/// 0 → 1 (+ overshoot) as a newborn leaves its parent (spring.bouncy), 1 when still.
fn growth(v: *const View, o: *const Organism, k: usize, life: f32, springs: bool) f32 {
    _ = v;
    if (!springs) return 1;
    const age = life - o.specs[k].born;
    if (age >= 1.2 or o.specs[k].born == 0) return 1;
    if (age <= 0) return 0;
    const f = anim.SpringSpec.bouncy;
    var s: anim.Spring = .{};
    _ = s.step(0, 0, f, true);
    return s.step(1, age, f, true);
}

fn drawGenome(v: *View, e: *draw.Emitter, L: *const OrgLayout, clip: Rect) void {
    const o = &v.aero.org;
    const g = L.genome;
    const l = &v.tok.look;
    e.rect(g, l.display_well, 6, clip);
    e.text(.micro, "GENOME", g.x + 8, g.y + 14, hex("#7dffd4"), g);
    var cur: [max_genes]f32 = undefined;
    o.current(&cur);
    const rows = @max(1, @as(usize, @intFromFloat((g.h - 26) / 15)));
    const n = @min(o.n_genes, rows);
    const parent: ?*const Specimen = if (o.specs[o.sel].parent >= 0) &o.specs[@intCast(o.specs[o.sel].parent)] else null;
    for (0..n) |k| {
        const y = g.y + 24 + @as(f32, @floatFromInt(k)) * 15;
        const nm = o.genes[k].name[0..o.genes[k].name_len];
        e.text(.micro, nm, g.x + 8, y + 9, hex("#9ff3ff"), .{ .x = g.x, .y = g.y, .w = g.w * 0.45, .h = g.h });
        const bx = g.x + g.w * 0.47;
        const bw = g.w * 0.5 - 6;
        e.rect(.{ .x = bx, .y = y + 4, .w = bw, .h = 4 }, tk.withAlpha(hex("#7dffd4"), 30), 2, g);
        const x = bx + bw * cur[k];
        const changed = if (parent) |pp| @abs(pp.genome[k] - o.specs[o.sel].genome[k]) > 0.02 else false;
        const c = tk.mix(hex("#2fe6d6"), if (cur[k] > 0.5) hex("#c9f75f") else hex("#4fb8ff"), @abs(cur[k] - 0.5) * 2);
        prim.shape(e, .{ .x = x - 5, .y = y + 1, .w = 10, .h = 10 }, c, .{ .corner = @splat(.round), .size = @splat(5), .material = .bubble, .mat = 1, .glow = if (changed) 4 else 0 }, g);
        if (changed) prim.shape(e, .{ .x = x - 7, .y = y - 1, .w = 14, .h = 14 }, hex("#ff4fd8"), .{ .corner = @splat(.round), .size = @splat(7), .stroke = 1 }, g);
    }
    if (o.n_genes > n) {
        var b: [32]u8 = undefined;
        e.text(.micro, std.fmt.bufPrint(&b, "+{d} more genes", .{o.n_genes - n}) catch "", g.x + 8, g.y + g.h - 6, hex("#2e8c77"), g);
    }
}

// ------------------------------------------------------------------ sample orbs editor

pub fn drawOrbs(v: *View, e: *draw.Emitter, p: *const core.Project, i: u16, r: Rect) void {
    _ = i;
    const l = &v.tok.look;
    const aero = l.aeroOn();
    const look: prim.OrbLook = if (aero) l.aero.orb else .flat;
    const life = lifeT(v);
    const cell: f32 = 112;
    const cols = @max(1, @as(usize, @intFromFloat(@floor((r.w - 8) / cell))));
    if (p.media.items.len == 0) {
        vw.textFit(e, .xs_medium, "No audio in the project yet: import a sample and it appears here as an orb.", r.x + 14, r.y + 22, v.tok.text_dim, r.w - 28, r);
        return;
    }
    for (p.media.items, 0..) |m, k| {
        const cx = r.x + 4 + (@as(f32, @floatFromInt(k % cols)) + 0.5) * cell;
        const cy = r.y + 8 + (@as(f32, @floatFromInt(k / cols)) + 0.5) * (cell + 8) - 8;
        if (cy - 50 > r.y + r.h) break;
        const st = v.aero.media.get(m.id) orelse MediaStats{};
        const rad: f32 = 34;
        const sel = v.aero.orb_sel != null and v.aero.orb_sel.? == k;
        // strata: 8 log bands bottom-up (low = warm … high = cool), heights = band energy
        var strata: [8]prim.Stratum = undefined;
        const band_cols = [_][]const u8{ "#ff6b7a", "#ff8a4a", "#ffb23a", "#c9f75f", "#86e05a", "#2fe6d6", "#4fb8ff", "#9ff3ff" };
        var lvl: f32 = 0.5;
        var ns: usize = 0;
        if (st.valid) {
            lvl = std.math.clamp(0.15 + st.rms * 2.2, 0.12, 0.95);
            for (0..8) |b| {
                strata[b] = .{ .color = hex(band_cols[b]), .frac = st.bands[b] * lvl };
            }
            ns = 8;
        }
        const ramp = [_][]const u8{ "#ff6b7a", "#ffb23a", "#86e05a", "#2fe6d6", "#4fb8ff", "#9ff3ff" };
        const core_c = hex(ramp[@min(ramp.len - 1, @as(usize, @intFromFloat(st.centroid * @as(f32, @floatFromInt(ramp.len)))))]);
        prim.orb(e, cx, cy, rad, hue(k), .{
            .look = look,
            .level = lvl,
            .time = life + @as(f32, @floatFromInt(k)) * 2.3,
            .strata = strata[0..ns],
            .bubbles = std.math.clamp(@as(f32, @floatFromInt(st.transients)) / 40, 0.05, 0.8),
            .core = if (st.valid) tk.withAlpha(core_c, 170) else null,
            .swell = 0.025,
            .glow = if (look == .alien) 5 else 0,
        }, r);
        // tick ring: one tick per second (≤ 48), lit arc = all
        const ticks: f32 = @min(48, @max(4, @round(st.seconds)));
        prim.arc(e, cx, cy, rad + 9, 0, std.math.tau * (1 - 1 / ticks), if (aero) hex("#0b5aa6") else v.tok.text_dim, .{ .thickness = 4, .tick_step = std.math.tau / ticks, .tick_w = 1 }, r);
        if (sel) prim.shape(e, .{ .x = cx - rad - 13, .y = cy - rad - 13, .w = 2 * rad + 26, .h = 2 * rad + 26 }, hex("#ff4fd8"), .{ .corner = @splat(.round), .size = @splat(rad + 13), .stroke = 2, .glow = 3 }, r);
        const nm = std.fs.path.basename(m.path.slice());
        const lw = @min(cell - 8, e.measure(.micro, nm));
        vw.textFit(e, .micro, nm, cx - lw / 2, cy + rad + 22, v.tok.text_primary, cell - 8, r);
        v.node(.{ .sample_orb = @intCast(k) }, .{ .x = cx - rad, .y = cy - rad, .w = 2 * rad, .h = 2 * rad }, r);
    }
}

// ------------------------------------------------------------------ input

pub fn pointerDown(v: *View, target: vw.Target, x: f32, clicks: u8) void {
    v.aero.gesture +%= 1;
    const o = &v.aero.org;
    const now = lifeOrClock(v);
    switch (target) {
        .orb_spec => |k| {
            if (k >= o.n) return;
            o.sel = k;
            o.morph = 0;
            if (o.b != null and o.b.? == k) o.b = null;
            if (clicks >= 2) o.replant();
            applyGenome(v);
        },
        .orb_act => |k| switch (k) {
            0 => {
                o.grow(6, now);
            },
            1 => o.specs[o.sel].keep = !o.specs[o.sel].keep,
            2 => {
                // B = the previous NOW's best sibling: the most recent other specimen
                if (o.b != null) o.b = null else {
                    var best: ?u16 = null;
                    var k2 = o.n;
                    while (k2 > 0) {
                        k2 -= 1;
                        if (k2 != o.sel) {
                            best = k2;
                            break;
                        }
                    }
                    o.b = best;
                }
            },
            3 => o.prune(),
            4 => o.replant(),
            actions.len => {
                o.dragging_morph = true;
                v.drag = .orb_morph;
                morphAt(v, x);
            },
            actions.len + 1 => v.anim.user = v.anim.motion().next(),
            else => {},
        },
        .sample_orb => |k| v.aero.orb_sel = k,
        .orb_pond => {},
        else => {},
    }
}

fn lifeOrClock(v: *const View) f32 {
    return if (v.anim.springs(v.tok.look.aero.motion)) v.anim.t else 0;
}

fn morphAt(v: *View, x: f32) void {
    const o = &v.aero.org;
    if (o.b == null) return;
    // the slider rect is recomputed from the last organism area drawn
    const ms = v.aero_morph_rect;
    if (ms.w <= 0) return;
    o.morph = std.math.clamp((x - ms.x) / ms.w, 0, 1);
    applyGenome(v);
}

pub fn pointerDrag(v: *View, x: f32) void {
    if (v.aero.org.dragging_morph) morphAt(v, x);
}
pub fn pointerUp(v: *View) void {
    v.aero.org.dragging_morph = false;
}

// ------------------------------------------------------------------ theme with the workspace

/// D78 P2: a workspace preset may carry its own look (`look = "alien-studio"`): switching to
/// that tab applies it, switching away restores the theme that was on before.
pub fn syncLook(v: *View) void {
    if (v.ws.list.items.len == 0) return;
    if (v.ll.ws_from != null) return; // D191: a layout shown while its card is hovered
    const k = v.ws.active;
    if (k == v.aero.last_ws) return;
    const first = v.aero.last_ws == std.math.maxInt(usize);
    v.aero.last_ws = k;
    const want = v.ws.list.items[k].base.look;
    const curr = v.tok.look.id.slice();
    if (want.len > 0) {
        if (!std.mem.eql(u8, want, curr)) {
            if (!v.aero.restore_set) {
                v.aero.restore = v.tok.look.id;
                v.aero.restore_set = true;
            }
            v.req(.{ .set_look = .{ .id = want } });
        }
    } else if (v.aero.restore_set and !first) {
        v.aero.restore_set = false;
        v.req(.{ .set_look = .{ .id = v.aero.restore.slice() } });
    }
}

test "geneClass: locks levels/routing/structure, prefers timbre" {
    try std.testing.expectEqual(GeneClass.locked, geneClass("Global Volume"));
    try std.testing.expectEqual(GeneClass.locked, geneClass("FX Chain Bypass"));
    try std.testing.expectEqual(GeneClass.locked, geneClass("Polyphony Limit"));
    try std.testing.expectEqual(GeneClass.locked, geneClass("Scene Mode"));
    try std.testing.expectEqual(GeneClass.locked, geneClass("M3: -"));
    try std.testing.expectEqual(GeneClass.sound, geneClass("A Filter 1 Cutoff"));
    try std.testing.expectEqual(GeneClass.sound, geneClass("A Osc 2 Detune"));
    try std.testing.expectEqual(GeneClass.other, geneClass("FX A1 Param 3"));
}

test "specColor: seed aqua, siblings differ, a child keeps its parent's direction" {
    var o: Organism = .{};
    o.n_genes = 8;
    o.specs[0] = .{};
    for (0..8) |g| o.specs[0].genome[g] = 0.5;
    o.n = 1;
    o.grow(4, 0);
    try std.testing.expectEqual(hue(0), specColor(&o, 0));
    var distinct: usize = 0;
    for (2..5) |k| if (specColor(&o, k) != specColor(&o, 1)) {
        distinct += 1;
    };
    try std.testing.expect(distinct >= 2);
}

// ------------------------------------------------------------------ MCP tree (D13)

pub fn writeTree(v: *const View, w: *std.Io.Writer, first: *bool, filter: View.TreeFilter, area_id: []const u8, r: Rect, organism: bool) !void {
    const put = View.put;
    const F = std.fmt.bufPrint;
    var idb: [64]u8 = undefined;
    var vb: [160]u8 = undefined;
    if (organism) {
        const o = &v.aero.org;
        const L = orgLayout(v, r);
        try put(w, first, filter, .{ .id = "organism", .parent = area_id, .role = "group", .name = "Organism", .rect = r, .visible = true, .value = try F(&vb, "{{\"device\":{d},\"demo\":{},\"specimens\":{d},\"genes\":{d},\"now\":{d},\"b\":{d},\"morph\":{d:.2},\"motion\":\"{s}\"}}", .{ o.dev, o.demo, o.n, o.n_genes, o.sel, if (o.b) |b| @as(i32, b) else -1, o.morph, @tagName(v.anim.motion()) }) });
        for (0..o.n) |k| {
            const rad = L.rad[k];
            const rr = Rect{ .x = L.pos[k][0] - rad, .y = L.pos[k][1] - rad, .w = 2 * rad, .h = 2 * rad };
            try put(w, first, filter, .{ .id = try F(&idb, "organism.specimen.{d:0>2}", .{k}), .parent = "organism", .role = "button", .name = if (k == o.sel) "NOW" else "specimen", .rect = rr, .visible = View.vis(rr, L.pond), .value = try F(&vb, "{{\"gen\":{d},\"parent\":{d},\"keep\":{}}}", .{ o.specs[k].gen, o.specs[k].parent, o.specs[k].keep }), .actions = "[\"click\",\"double_click\"]" });
        }
        var br: [actions.len + 2]Rect = undefined;
        barRects(&L, &br);
        const names = actions ++ [_][]const u8{ "Morph A-B", "Motion" };
        for (br, 0..) |b, k| try put(w, first, filter, .{ .id = try F(&idb, "organism.act.{d}", .{k}), .parent = "organism", .role = if (k == actions.len) "slider" else "button", .name = names[k], .rect = b, .visible = true, .actions = if (k == actions.len) "[\"click\",\"drag\"]" else "[\"click\"]" });
        // the live orb: engine readouts of the native instrument the organism grows
        if (v.aero.native_kind) |nk| if (!o.demo and o.dev != 0) {
            var g: [3]f32 = .{ 0, 0, 0 };
            for (v.status.fx_gr) |x| if (x.dev == o.dev) {
                g = x.gr;
            };
            const sp = nk == .specimen;
            const lr = Rect{ .x = L.pond.x + L.pond.w - 74, .y = L.pond.y + 16, .w = 60, .h = 60 };
            try put(w, first, filter, .{ .id = "organism.live", .parent = "organism", .role = "meter", .name = "Live orb", .rect = lr, .visible = true, .value = try F(&vb, "{{\"level\":{d:.5},\"centroid_hz\":{d:.1},\"lfo\":{d:.3}}}", .{ g[0], if (sp) g[1] else 0, if (sp) g[2] else 0 }) });
        };
    } else {
        const p = v.project orelse return;
        const cell: f32 = 112;
        const cols = @max(1, @as(usize, @intFromFloat(@floor((r.w - 8) / cell))));
        for (p.media.items, 0..) |m, k| {
            const cx = r.x + 4 + (@as(f32, @floatFromInt(k % cols)) + 0.5) * cell;
            const cy = r.y + 8 + (@as(f32, @floatFromInt(k / cols)) + 0.5) * (cell + 8) - 8;
            const st = v.aero.media.get(m.id) orelse MediaStats{};
            const rr = Rect{ .x = cx - 34, .y = cy - 34, .w = 68, .h = 68 };
            try put(w, first, filter, .{ .id = try F(&idb, "orbs.sample.{d}", .{k}), .parent = area_id, .role = "button", .name = std.fs.path.basename(m.path.slice()), .rect = rr, .visible = View.vis(rr, r), .value = try F(&vb, "{{\"media\":{d},\"rms\":{d:.3},\"centroid\":{d:.3},\"transients\":{d},\"seconds\":{d:.2}}}", .{ m.id, st.rms, st.centroid, st.transients, st.seconds }), .actions = "[\"click\"]" });
        }
    }
}

// ------------------------------------------------------------------ tests

test "organism: grow, prune keeps ancestors + kept, replant, morph" {
    var o: Organism = .{};
    o.n_genes = 4;
    for (0..4) |g| o.genes[g] = .{ .id = @intCast(g), .steps = if (g == 3) 4 else 0 };
    o.specs[0] = .{};
    o.specs[0].genome[0..4].* = .{ 0.5, 0.5, 0.5, 0 };
    o.n = 1;
    o.grow(6, 0);
    try std.testing.expectEqual(@as(u16, 7), o.n);
    for (o.specs[1..7]) |s| {
        try std.testing.expectEqual(@as(i16, 0), s.parent);
        try std.testing.expectEqual(@as(u8, 1), s.gen);
        for (s.genome[0..3]) |x| try std.testing.expect(x >= 0 and x <= 1 and @abs(x - 0.5) <= 0.23);
        const st = s.genome[3] * 3; // stepped gene stays on a step
        try std.testing.expectApproxEqAbs(@round(st), st, 1e-5);
    }
    o.sel = 3;
    o.grow(2, 0);
    o.specs[5].keep = true;
    o.sel = 8;
    o.prune();
    // left: seed, 3 (ancestor of NOW), 5 (kept), 8 (NOW)
    try std.testing.expectEqual(@as(u16, 4), o.n);
    try std.testing.expectEqual(@as(i16, 1), o.specs[o.sel].parent);
    try std.testing.expect(o.specs[2].keep);
    // morph
    o.b = 2;
    o.morph = 0.5;
    var g: [max_genes]f32 = undefined;
    o.current(&g);
    try std.testing.expectApproxEqAbs((o.specs[o.sel].genome[0] + o.specs[2].genome[0]) / 2, g[0], 1e-6);
    try std.testing.expectEqual(o.specs[2].genome[3], g[3]); // stepped: flips at 50 %
    o.replant();
    try std.testing.expectEqual(@as(u16, 1), o.n);
    try std.testing.expectEqual(@as(i16, -1), o.specs[0].parent);
}

test "statsFromLevel: loudness, centroid, transients, bands" {
    // 8 slices: silence, then a loud bright hit, decays
    const pk = [_]u8{ 0, 0, 200, 150, 90, 40, 200, 120 };
    var words: [16]u32 = undefined;
    for (pk, 0..) |x, i| words[i * 2] = @as(u32, x) | (@as(u32, x / 2) << 8) | (@as(u32, 180) << 16);
    for (0..8) |i| words[i * 2 + 1] = 0;
    var spec: [8 * 16]u32 = @splat(0);
    for (0..8) |i| spec[i * 16 + 15] = 0xff00_0000; // energy only in the top bin
    const s = statsFromLevel(&words, &spec, 48000 * 2, 48000);
    try std.testing.expect(s.valid);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0 / 255.0), s.peak, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0 / 255.0), s.centroid, 1e-6);
    try std.testing.expectEqual(@as(u32, 2), s.transients);
    try std.testing.expectApproxEqAbs(@as(f32, 2), s.seconds, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), s.bands[7], 1e-6);
}
