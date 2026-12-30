//! R39 — Live 3D PDB 8EE9 Protein–DNA `ATG` Structural Slice Viewport & Genomic Codon Sequencer.
//!
//! Renders true 1.22 A X-ray crystallographic coordinates of Human PU.1 ETS-Domain bound to
//! 15-bp B-DNA `5'-ATAAAAGGA[ATG]GGG-3'` (baked in `helix_data.zig`) from a camera-inside-the-
//! groove perspective with:
//!   - Interactive crystallographic Z-slice scanning plane (lockable to the DAW playhead),
//!   - Quantized 2Fo-Fc electron-density contour shells around heavy atoms near the slice plane,
//!   - Canonical Watson-Crick H-bond rungs (2 for A=T, 3 for G===C) in the nucleotide palette,
//!   - Shallow-DOF PU.1 alpha3 recognition helix (F:222-237) docking into the major groove,
//!   - Audio-reactive B-factor micro-vibration from the live master meter,
//!   - 1-click "Sonify ATG" MIDI clip generator mapping bases & H-bonds to scale-quantized chords.
const std = @import("std");
const core = @import("core");
const tk = @import("tokens.zig");
const draw = @import("draw.zig");
const prim = @import("prim.zig");
const skin = @import("skin.zig");
const vw = @import("view.zig");
const data = @import("helix_data.zig");

const View = vw.View;
const Rect = draw.Rect;
const Emitter = draw.Emitter;
const Rgba = tk.Rgba;

pub const State = struct {
    /// Active crystallographic slice plane along the helical Z-axis (A; 0.0 = center of ATG).
    z_slice: f32 = 0.0,
    /// Camera orbit angles (radians). Default frames camera inside the major groove looking at ATG.
    yaw: f32 = 0.52,
    pitch: f32 = 0.22,
    /// Lock Z-slice plane to DAW transport playhead during playback.
    play_lock: bool = true,
    /// Show 2Fo-Fc quantized electron-density contour rings.
    show_density: bool = true,
    /// Show PU.1 ETS-Domain alpha3 recognition helix & contacts.
    show_protein: bool = true,
    /// Musical scale index for codon sonification (0..3).
    scale: u8 = 0,
    /// Cached canvas rect from the last frame (for drag/wheel math).
    canvas: Rect = .{},
};

pub const Btn = enum(u8) {
    focus_atg = 0,
    play_lock = 1,
    density = 2,
    protein = 3,
    scale = 4,
    sonify = 5,
};

pub const scale_names = [_][]const u8{ "C Minor", "D Dorian", "F# Lydian", "A Phrygian" };

pub const CodonNote = struct {
    tick: core.Tick,
    length: core.Tick,
    key: u8,
    velocity: f32,
};

/// Nucleotide palette (A cyan, T coral, G amber-gold, C violet) with light-theme legibility guard.
fn baseColor(t: *const tk.Tokens, bg: Rgba, base: u8) Rgba {
    const raw: Rgba = switch (base) {
        'A' => tk.rgba(0, 240, 216, 255),
        'T' => tk.rgba(255, 79, 154, 255),
        'G' => tk.rgba(255, 184, 48, 255),
        'C' => tk.rgba(157, 123, 255, 255),
        else => t.accent,
    };
    return skin.legibleAt(t, raw, bg, 3.2);
}

fn elemColor(t: *const tk.Tokens, bg: Rgba, elem: u8, base: u8) Rgba {
    return switch (elem) {
        1 => skin.legibleAt(t, tk.rgba(72, 185, 255, 255), bg, 3.0), // N
        2 => skin.legibleAt(t, tk.rgba(255, 92, 122, 255), bg, 3.0), // O
        3 => skin.legibleAt(t, tk.rgba(255, 184, 48, 255), bg, 3.0), // P
        else => baseColor(t, bg, base), // C inherits nucleotide tint
    };
}

/// Deterministic codon sonifier: maps PDB 8EE9's 15-bp duplex (`5'-ATAAAAGGA[ATG]GGG-3'`)
/// into musical notes (up to 48 notes) using base identity (`A/T/G/C`) for scale degree and
/// Watson-Crick H-bond count (`2` for A=T dyad, `3` for G===C triad) for harmonic density.
/// The `5'-ATG-3'` start codon (`bp 9..11`) triggers full accented voicings.
pub fn buildCodonNotes(scale_idx: u8, out: []CodonNote) usize {
    const scales = [4][7]u8{
        .{ 0, 2, 3, 5, 7, 8, 10 }, // C Minor (root 48)
        .{ 2, 4, 5, 7, 9, 11, 12 }, // D Dorian (root 48)
        .{ 6, 8, 10, 12, 13, 15, 17 }, // F# Lydian (root 48)
        .{ 9, 10, 12, 14, 16, 17, 19 }, // A Phrygian (root 48)
    };
    const sc = scales[scale_idx % scales.len];
    const tpq = core.time.ticks_per_quarter;
    const step: core.Tick = @divTrunc(tpq, 2); // 1/8 note per base pair -> ~2 bars
    var n: usize = 0;

    for (data.base_pairs, 0..) |bp, i| {
        if (n >= out.len) break;
        const deg: usize = switch (bp.base) {
            'A' => 0,
            'T' => 2,
            'G' => 4,
            'C' => 5,
            else => 1,
        };
        const oct: u8 = if (bp.base == 'G' or bp.base == 'C') 60 else 48;
        const root_key: u8 = @min(108, oct + sc[deg % 7]);
        const tick: core.Tick = @as(core.Tick, @intCast(i)) * step;
        const len: core.Tick = if (bp.is_atg) step * 2 else @divTrunc(step * 3, 4);
        const vel: f32 = if (bp.is_atg) 0.94 else if (bp.hbonds == 3) 0.78 else 0.66;

        out[n] = .{ .tick = tick, .length = len, .key = root_key, .velocity = vel };
        n += 1;

        // Watson-Crick H-bond harmonics: A=T (2 H-bonds) adds 1 upper voice on ATG/even steps;
        // G===C (3 H-bonds) adds a richer harmonic pair.
        if (n < out.len and (bp.is_atg or bp.hbonds == 3)) {
            const deg2 = (deg + 2) % 7;
            const k2: u8 = @min(115, oct + sc[deg2] + if (deg2 < deg) @as(u8, 12) else 0);
            out[n] = .{ .tick = tick, .length = len, .key = k2, .velocity = vel * 0.82 };
            n += 1;
        }
        if (n < out.len and (bp.is_atg or (bp.hbonds == 3 and (i % 2 == 0)))) {
            const deg3 = (deg + 4) % 7;
            const k3: u8 = @min(118, oct + 12 + sc[deg3]);
            out[n] = .{ .tick = tick, .length = len, .key = k3, .velocity = vel * 0.72 };
            n += 1;
        }
    }
    return n;
}

const Proj = struct {
    sx: f32,
    sy: f32,
    depth: f32, // camera-space depth (> 0 in front of camera)
    scale: f32,
};

fn project(pt: [3]f32, yaw: f32, pitch: f32, z_off: f32, r: Rect) ?Proj {
    // Center camera around active Z-slice inside the groove (full-frame close-up)
    const x0 = pt[0];
    const y0 = pt[1];
    const z0 = pt[2] - z_off;

    const cy = @cos(yaw);
    const sy = @sin(yaw);
    const cp = @cos(pitch);
    const sp = @sin(pitch);

    // Rotate around Y (helical sweep) then X (tilt)
    const rx = x0 * cy + z0 * sy;
    const rz1 = -x0 * sy + z0 * cy;
    const ry = y0 * cp - rz1 * sp;
    const rz = y0 * sp + rz1 * cp;

    // Camera positioned close inside the major groove (22 A from slice center)
    const cam_d: f32 = 22.0;
    const depth = cam_d + rz;
    if (depth < 2.5) return null;

    const fov = @min(r.w, r.h) * 1.15;
    const sc = fov / depth;
    return .{
        .sx = r.x + r.w * 0.48 + rx * sc,
        .sy = r.y + r.h * 0.50 - ry * sc,
        .depth = depth,
        .scale = sc,
    };
}

fn nearestBasePair(z: f32) usize {
    var best: usize = 9; // C:11 A (ATG start)
    var best_d: f32 = 1e9;
    for (data.base_pairs, 0..) |bp, i| {
        const d = @abs(bp.z_mid - z);
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// Active Z-slice accounting for Playhead Lock during transport playback.
pub fn activeSliceZ(v: *const View) f32 {
    if (v.helix.play_lock and v.status.playing) {
        const tpq: f64 = @floatFromInt(core.time.ticks_per_quarter);
        const beats: f64 = @as(f64, @floatFromInt(@max(0, v.status.playhead))) / tpq;
        // 1 base pair every 0.5 beat (8th notes), looping across the 15-bp duplex
        const phase: f32 = @floatCast(@mod(beats * 2.0, @as(f64, @floatFromInt(data.base_pairs.len))));
        const idx: usize = @min(data.base_pairs.len - 1, @as(usize, @intFromFloat(@floor(phase))));
        const next: usize = @min(data.base_pairs.len - 1, idx + 1);
        const frac = phase - @floor(phase);
        return data.base_pairs[idx].z_mid * (1.0 - frac) + data.base_pairs[next].z_mid * frac;
    }
    return v.helix.z_slice;
}

// ------------------------------------------------------------------ drawing

pub fn draw_(v: *View, e: *Emitter, p: *const core.Project, area: Rect) void {
    _ = p;
    if (area.w < 40 or area.h < 40) return;
    const t = &v.tok;
    const pad: f32 = 8;
    const tb_h: f32 = 24;
    const seq_h: f32 = 26;

    // 1. Compact top control strip
    const tb = Rect{ .x = area.x + pad, .y = area.y + 4, .w = @max(1, area.w - pad * 2), .h = tb_h };
    var bx = tb.x;
    const buttons = [_]struct { btn: Btn, label: []const u8, w: f32, on: bool, accent: bool }{
        .{ .btn = .focus_atg, .label = "Focus ATG", .w = 68, .on = @abs(activeSliceZ(v)) < 2.2, .accent = false },
        .{ .btn = .play_lock, .label = "Play Sync", .w = 64, .on = v.helix.play_lock, .accent = false },
        .{ .btn = .density, .label = "2Fo-Fc", .w = 50, .on = v.helix.show_density, .accent = false },
        .{ .btn = .protein, .label = "PU.1 a3", .w = 54, .on = v.helix.show_protein, .accent = false },
        .{ .btn = .scale, .label = scale_names[v.helix.scale % scale_names.len], .w = 72, .on = false, .accent = false },
        .{ .btn = .sonify, .label = "Sonify ATG", .w = 76, .on = true, .accent = true },
    };
    for (buttons) |b| {
        if (bx + b.w > tb.x + tb.w) break;
        const br = Rect{ .x = bx, .y = tb.y + 2, .w = b.w, .h = 20 };
        const col = if (b.accent) tk.rgba(0, 240, 216, 255) else t.accent;
        v.button(e, br, b.label, b.on, col, tb);
        v.node(.{ .helix_btn = @intFromEnum(b.btn) }, br, tb);
        bx += b.w + 4;
    }
    if (bx + 110 < tb.x + tb.w) {
        const z_now = activeSliceZ(v);
        const bp = data.base_pairs[nearestBasePair(z_now)];
        var info_b: [64]u8 = undefined;
        const info = std.fmt.bufPrint(&info_b, "PDB 8EE9 1.22A · C:{d}({c})={c} · z={d:.1}A", .{ bp.res_c, bp.base, bp.comp, z_now }) catch "PDB 8EE9";
        const iw = e.measure(.micro, info);
        vw.textFit(e, .micro, info, tb.x + tb.w - @min(iw, tb.x + tb.w - bx), tb.y + 15, t.text_secondary, tb.x + tb.w - bx, tb);
    }

    // 2. Main 3D camera-inside-the-groove structural viewport
    const canvas = Rect{
        .x = area.x + pad,
        .y = tb.y + tb.h + 4,
        .w = @max(1, area.w - pad * 2),
        .h = @max(1, area.h - tb_h - seq_h - 18),
    };
    v.helix.canvas = canvas;
    v.node(.helix_canvas, canvas, area);

    const bg = if (t.look.light) t.surface_inset else tk.rgba(4, 7, 11, 255);
    e.rect(canvas, bg, t.radius_sm, area);
    const cl = canvas.intersect(area);

    // Subtle cryo-EM radial vignette & crystallographic crosshair grid
    const cx = canvas.x + canvas.w * 0.48;
    const cy = canvas.y + canvas.h * 0.50;
    const grid_c = if (t.look.light) tk.withAlpha(t.text_primary, 20) else tk.rgba(30, 62, 84, 55);
    e.rect(.{ .x = canvas.x, .y = cy, .w = canvas.w, .h = 1 }, grid_c, 0, cl);
    e.rect(.{ .x = cx, .y = canvas.y, .w = 1, .h = canvas.h }, grid_c, 0, cl);
    // Concentric cryo-EM angular scale reticles
    for ([_]f32{ 0.22, 0.42, 0.64 }) |frac| {
        const rad = @min(canvas.w, canvas.h) * frac;
        prim.arc(e, cx, cy, rad, 0, 2.0 * std.math.pi, tk.withAlpha(grid_c, 36), .{ .thickness = 1 }, cl);
    }

    const z_slice = activeSliceZ(v);
    const meter = @max(v.status.master.rms[0], v.status.master.rms[1]);
    const vib = std.math.clamp(meter, 0.0, 1.0) * 0.35;
    const yaw = v.helix.yaw + (if (v.status.playing) @as(f32, @floatCast(@sin(v.anim.t * 0.35) * 0.14)) else 0.0);
    const pitch = v.helix.pitch;

    // 2a. PU.1 ETS-Domain protein ribbon (Chain F) with shallow DOF & glowing alpha3 helix (F:222..237)
    if (v.helix.show_protein) {
        const a3_col = skin.legibleAt(t, tk.rgba(255, 184, 48, 255), bg, 3.2);
        const bg_prot = if (t.look.light) tk.withAlpha(t.text_secondary, 85) else tk.rgba(90, 130, 165, 90);
        for (0..data.protein_ca.len - 1) |i| {
            const n0 = data.protein_ca[i];
            const n1 = data.protein_ca[i + 1];
            const p0 = project(n0.pos, yaw, pitch, z_slice, canvas) orelse continue;
            const p1 = project(n1.pos, yaw, pitch, z_slice, canvas) orelse continue;
            const zdist = @abs((n0.pos[2] + n1.pos[2]) * 0.5 - z_slice);
            const dof = std.math.clamp(1.0 - zdist / 24.0, 0.12, 1.0);
            const is_a3 = n0.is_alpha3 and n1.is_alpha3;
            const w: f32 = if (is_a3) std.math.clamp(p0.scale * 0.24, 2.0, 6.5) else std.math.clamp(p0.scale * 0.10, 1.0, 2.5);
            const base_a: f32 = if (is_a3) 225.0 else 110.0;
            const alpha: u8 = @intFromFloat(std.math.clamp(base_a * dof, 18.0, 235.0));
            e.segment(p0.sx, p0.sy, p1.sx, p1.sy, w, tk.withAlpha(if (is_a3) a3_col else bg_prot, alpha), cl);
        }
        // Recognition alpha3 groove contact sidechain tips
        for (data.alpha3_contacts) |ca| {
            const pr = project(ca.pos, yaw, pitch, z_slice, canvas) orelse continue;
            const zdist = @abs(ca.pos[2] - z_slice);
            const dof = std.math.clamp(1.0 - zdist / 16.0, 0.18, 1.0);
            const rad = std.math.clamp(pr.scale * 0.26, 2.0, 7.0);
            const cc = tk.withAlpha(a3_col, @intFromFloat(220.0 * dof));
            prim.shape(e, .{ .x = pr.sx - rad, .y = pr.sy - rad, .w = rad * 2, .h = rad * 2 }, cc, .{ .corner = @splat(.round), .size = @splat(rad), .glow = t.look.glowOf(4.0 * dof) }, cl);
        }
    }

    // 2b. Double-helix phosphate backbones (Sense 5'->3' Chain C & Antisense 3'->5' Chain D)
    const sense_bb = skin.legibleAt(t, tk.rgba(0, 240, 216, 255), bg, 3.0);
    const anti_bb = skin.legibleAt(t, tk.rgba(255, 79, 154, 255), bg, 3.0);
    for (0..data.base_pairs.len - 1) |i| {
        const b0 = data.base_pairs[i];
        const b1 = data.base_pairs[i + 1];
        const zdist = @abs((b0.z_mid + b1.z_mid) * 0.5 - z_slice);
        const dof = std.math.clamp(1.0 - zdist / 22.0, 0.15, 1.0);
        if (project(b0.p_sense, yaw, pitch, z_slice, canvas)) |ps0| if (project(b1.p_sense, yaw, pitch, z_slice, canvas)) |ps1| {
            const w = std.math.clamp(ps0.scale * 0.22, 1.5, 5.5);
            e.segment(ps0.sx, ps0.sy, ps1.sx, ps1.sy, w, tk.withAlpha(sense_bb, @intFromFloat(210.0 * dof)), cl);
        };
        if (project(b0.p_anti, yaw, pitch, z_slice, canvas)) |pa0| if (project(b1.p_anti, yaw, pitch, z_slice, canvas)) |pa1| {
            const w = std.math.clamp(pa0.scale * 0.22, 1.5, 5.5);
            e.segment(pa0.sx, pa0.sy, pa1.sx, pa1.sy, w, tk.withAlpha(anti_bb, @intFromFloat(190.0 * dof)), cl);
        };
    }

    // 2c. Base-pair rungs with exact Watson-Crick H-bond multiplicity (2 for A=T, 3 for G===C)
    for (data.base_pairs) |bp| {
        const zdist = @abs(bp.z_mid - z_slice);
        const in_slice = zdist < 3.4;
        const dof = std.math.clamp(1.0 - zdist / 20.0, 0.14, 1.0);
        const bc = baseColor(t, bg, bp.base);
        const cc = baseColor(t, bg, bp.comp);

        const ps = project(bp.p_sense, yaw, pitch, z_slice, canvas);
        const bs = project(bp.b_sense, yaw, pitch, z_slice, canvas);
        const ba = project(bp.b_anti, yaw, pitch, z_slice, canvas);
        const pa = project(bp.p_anti, yaw, pitch, z_slice, canvas);

        const seg_w: f32 = if (in_slice) 2.5 else 1.4;
        if (ps != null and bs != null) {
            e.segment(ps.?.sx, ps.?.sy, bs.?.sx, bs.?.sy, seg_w, tk.withAlpha(bc, @intFromFloat(210.0 * dof)), cl);
        }
        if (pa != null and ba != null) {
            e.segment(pa.?.sx, pa.?.sy, ba.?.sx, ba.?.sy, seg_w, tk.withAlpha(cc, @intFromFloat(195.0 * dof)), cl);
        }
        if (bs != null and ba != null) {
            const s0 = bs.?;
            const s1 = ba.?;
            // Draw 2 parallel H-bonds (A=T) or 3 parallel H-bonds (G===C)
            const dx = s1.sx - s0.sx;
            const dy = s1.sy - s0.sy;
            const dl = @max(1.0, @sqrt(dx * dx + dy * dy));
            const nx = -dy / dl;
            const ny = dx / dl;
            const hb_base: f32 = if (bp.is_atg or in_slice) 235.0 else 120.0;
            const h_alpha: u8 = @intFromFloat(std.math.clamp(hb_base * dof, 24.0, 245.0));
            const h_col = if (bp.is_atg) tk.withAlpha(tk.rgba(232, 246, 255, 255), h_alpha) else tk.withAlpha(bc, h_alpha);
            const n_hb: usize = bp.hbonds;
            const hb_sp: f32 = if (in_slice) 3.4 else 2.2;
            const hb_w: f32 = if (in_slice) 1.6 else 1.0;
            for (0..n_hb) |hi| {
                const off = (@as(f32, @floatFromInt(hi)) - (@as(f32, @floatFromInt(n_hb - 1)) * 0.5)) * hb_sp;
                e.segment(s0.sx + nx * off, s0.sy + ny * off, s1.sx + nx * off, s1.sy + ny * off, hb_w, h_col, cl);
            }
            // Base-pair node marker + label for bases near the slice plane
            const nr = std.math.clamp(s0.scale * (if (bp.is_atg) @as(f32, 0.34) else 0.22), 2.5, 9.0);
            prim.shape(e, .{ .x = s0.sx - nr, .y = s0.sy - nr, .w = nr * 2, .h = nr * 2 }, tk.withAlpha(bc, @intFromFloat(235.0 * dof)), .{ .corner = @splat(.round), .size = @splat(nr), .glow = if (bp.is_atg or in_slice) t.look.glowOf(5.0) else 0 }, cl);
            if (in_slice or bp.is_atg) {
                var lb: [4]u8 = .{ bp.base, 0, 0, 0 };
                e.text(.micro, lb[0..1], s0.sx - 3, s0.sy - nr - 3, tk.withAlpha(bc, 240), cl);
            }
        }
    }

    // 2d. Quantized 2Fo-Fc crystallographic electron-density contour shells around ATG heavy atoms
    if (v.helix.show_density) {
        const t_phase: f32 = @floatCast(v.anim.t * 6.0);
        for (data.atg_atoms, 0..) |at, ai| {
            const zdist = @abs(at.pos[2] - z_slice);
            if (zdist > 5.2) continue;
            const slice_w = std.math.clamp(1.0 - zdist / 5.2, 0.0, 1.0);
            // Audio-reactive B-factor thermal displacement
            const bf_norm = std.math.clamp(at.bfactor / 30.0, 0.25, 1.4);
            const jx = vib * bf_norm * @sin(t_phase + @as(f32, @floatFromInt(ai)) * 1.7);
            const jy = vib * bf_norm * @cos(t_phase * 1.13 + @as(f32, @floatFromInt(ai)) * 2.3);
            const pos = [3]f32{ at.pos[0] + jx, at.pos[1] + jy, at.pos[2] };
            const pr = project(pos, yaw, pitch, z_slice, canvas) orelse continue;
            const col = elemColor(t, bg, at.elem, at.base);

            // 3 terraced/quantized electron-density sigma contours (1σ, 2σ, 3σ)
            const r1 = std.math.clamp(pr.scale * 0.52 * slice_w, 2.0, 16.0);
            const r2 = r1 * 0.64;
            const r3 = @max(1.5, r1 * 0.28);
            prim.arc(e, pr.sx, pr.sy, r1, 0, 2.0 * std.math.pi, tk.withAlpha(col, @intFromFloat(85.0 * slice_w)), .{ .thickness = 1.0 }, cl);
            prim.arc(e, pr.sx, pr.sy, r2, 0, 2.0 * std.math.pi, tk.withAlpha(col, @intFromFloat(145.0 * slice_w)), .{ .thickness = 1.2 }, cl);
            prim.shape(e, .{ .x = pr.sx - r3, .y = pr.sy - r3, .w = r3 * 2, .h = r3 * 2 }, tk.withAlpha(col, @intFromFloat(235.0 * slice_w)), .{ .corner = @splat(.round), .size = @splat(r3) }, cl);
        }
    }

    // Corner HUD annotations inside the viewport
    const hud_c = if (t.look.light) t.text_secondary else tk.rgba(169, 197, 217, 210);
    e.text(.micro, "5'-ATG-3' / 3'-TAC-5'  SLICE", canvas.x + 8, canvas.y + 14, baseColor(t, bg, 'A'), cl);
    e.text(.micro, "Drag: orbit · Wheel: Z-slice", canvas.x + 8, canvas.y + canvas.h - 6, hud_c, cl);
    const frame_txt = "PU.1 ETS alpha3 (F:222-237)";
    const fw = e.measure(.micro, frame_txt);
    if (canvas.w > fw + 170) {
        e.text(.micro, frame_txt, canvas.x + canvas.w - fw - 8, canvas.y + 14, baseColor(t, bg, 'G'), cl);
    }

    // 3. Bottom 15-bp nucleotide sequence & Z-slice scrub strip (`5'-ATAAAAGGA[ATG]GGG-3'`)
    const seq_r = Rect{ .x = area.x + pad, .y = canvas.y + canvas.h + 4, .w = canvas.w, .h = seq_h };
    e.rect(seq_r, t.surface_panel, t.radius_sm, area);
    const active_idx = nearestBasePair(z_slice);
    const cw = seq_r.w / @as(f32, @floatFromInt(data.base_pairs.len));
    for (data.base_pairs, 0..) |bp, i| {
        const cr = Rect{ .x = seq_r.x + @as(f32, @floatFromInt(i)) * cw + 1, .y = seq_r.y + 2, .w = @max(1, cw - 2), .h = seq_r.h - 4 };
        const bc = baseColor(t, t.surface_panel, bp.base);
        const is_act = i == active_idx;
        if (is_act) {
            e.rect(cr, tk.withAlpha(bc, 75), 3, seq_r.intersect(area));
        } else if (bp.is_atg) {
            e.rect(cr, tk.withAlpha(bc, 32), 3, seq_r.intersect(area));
        }
        // Highlight bar at top of ATG start codon
        if (bp.is_atg) e.rect(.{ .x = cr.x, .y = cr.y, .w = cr.w, .h = 2 }, bc, 0, seq_r.intersect(area));
        var ch: [2]u8 = .{ bp.base, 0 };
        const tx = cr.x + @max(1, (cr.w - e.measure(.micro, ch[0..1])) * 0.5);
        e.text(.micro, ch[0..1], tx, cr.y + cr.h * 0.5 + 3.5, if (is_act or bp.is_atg) bc else t.text_secondary, seq_r.intersect(area));
        // Clicking any base-pair tile jumps the Z-slice straight to it (`helix_btn` 16..31)
        v.node(.{ .helix_btn = @intCast(16 + i) }, cr, seq_r.intersect(area));
    }
}

// ------------------------------------------------------------------ interaction

pub fn pointerDown(v: *View, target: vw.Target, x: f32, y: f32) void {
    switch (target) {
        .helix_btn => |k| {
            if (k >= 16 and k < 16 + data.base_pairs.len) {
                v.helix.play_lock = false;
                v.helix.z_slice = data.base_pairs[k - 16].z_mid;
                return;
            }
            switch (@as(Btn, @enumFromInt(@min(k, @intFromEnum(Btn.sonify))))) {
                .focus_atg => {
                    v.helix.play_lock = false;
                    v.helix.z_slice = 0.0;
                    v.helix.yaw = 0.52;
                    v.helix.pitch = 0.22;
                },
                .play_lock => v.helix.play_lock = !v.helix.play_lock,
                .density => v.helix.show_density = !v.helix.show_density,
                .protein => v.helix.show_protein = !v.helix.show_protein,
                .scale => v.helix.scale = (v.helix.scale + 1) % @as(u8, @intCast(scale_names.len)),
                .sonify => v.req(.{ .sonify_helix = .{ .scale = v.helix.scale } }),
            }
        },
        .helix_canvas => {
            v.drag = .{ .helix_orbit = .{ .x0 = x, .y0 = y, .yaw0 = v.helix.yaw, .pitch0 = v.helix.pitch } };
        },
        else => {},
    }
}

pub fn pointerDrag(v: *View, x0: f32, y0: f32, yaw0: f32, pitch0: f32, x: f32, y: f32) void {
    v.helix.yaw = yaw0 + (x - x0) * 0.012;
    v.helix.pitch = std.math.clamp(pitch0 + (y - y0) * 0.010, -1.25, 1.25);
}

pub fn wheel(v: *View, dy: f32) void {
    v.helix.play_lock = false;
    v.helix.z_slice = std.math.clamp(v.helix.z_slice - dy * 0.65, data.z_min, data.z_max);
}

// ------------------------------------------------------------------ tests

test "R39 helix_ui: PDB 8EE9 coordinates & ATG codon sonifier produce valid musical MIDI notes" {
    const testing = std.testing;
    // Verify real ATG start codon is centered at z ~ 0 and has canonical Watson-Crick pairing
    try testing.expectEqual(@as(usize, 15), data.base_pairs.len);
    try testing.expectEqual(@as(u8, 'A'), data.base_pairs[9].base);
    try testing.expectEqual(@as(u8, 'T'), data.base_pairs[9].comp);
    try testing.expectEqual(@as(u8, 2), data.base_pairs[9].hbonds);
    try testing.expect(data.base_pairs[9].is_atg);
    try testing.expectEqual(@as(u8, 'T'), data.base_pairs[10].base);
    try testing.expectEqual(@as(u8, 'A'), data.base_pairs[10].comp);
    try testing.expect(data.base_pairs[10].is_atg);
    try testing.expectEqual(@as(u8, 'G'), data.base_pairs[11].base);
    try testing.expectEqual(@as(u8, 'C'), data.base_pairs[11].comp);
    try testing.expectEqual(@as(u8, 3), data.base_pairs[11].hbonds);
    try testing.expect(data.base_pairs[11].is_atg);
    try testing.expect(@abs(data.base_pairs[10].z_mid) < 1.5);
    try testing.expect(data.atg_atoms.len > 100);
    try testing.expectEqual(@as(usize, 91), data.protein_ca.len);

    // Verify codon sonifier across all 4 scales
    for (0..4) |sc| {
        var notes: [64]CodonNote = undefined;
        const n = buildCodonNotes(@intCast(sc), &notes);
        try testing.expect(n >= 24);
        for (notes[0..n]) |nt| {
            try testing.expect(nt.key >= 36 and nt.key <= 120);
            try testing.expect(nt.length > 0);
            try testing.expect(nt.velocity > 0.4 and nt.velocity <= 1.0);
        }
    }

    // Verify rendering .helix_slice in a live headless View emits quads/text and clicking Sonify emits .sonify_helix
    var v = try View.init(testing.allocator, tk.defaults());
    defer v.deinit();
    v.resize(1280, 720, 2);
    var proj: core.Project = .{};
    defer proj.deinit(testing.allocator);
    _ = try proj.apply(testing.allocator, .{ .add_track = .{ .name = core.Name.from("Synth"), .kind = .midi } });
    const av = @import("areas_view.zig");
    const main_id = av.tree(&v).find("main") orelse 0;
    _ = try av.apply(&v, main_id, .{ .set_editor = .helix_slice });
    _ = v.update(&proj, .{}, .{});
    const sonify_node = v.findNode(.{ .helix_btn = @intFromEnum(Btn.sonify) }) orelse return error.MissingSonifyButton;
    try testing.expect(sonify_node.rect.w > 40 and sonify_node.rect.h >= 16);
    try v.inject(.{ .pointer_down = .{ .x = sonify_node.rect.x + 4, .y = sonify_node.rect.y + 4 } });
    const reqs = v.update(&proj, .{}, .{});
    var saw_req = false;
    for (reqs) |r| if (r == .sonify_helix) {
        saw_req = true;
    };
    try testing.expect(saw_req);
}
