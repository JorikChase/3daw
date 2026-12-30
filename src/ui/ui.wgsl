// 3DAW UI shader (R4, D49). One pipeline, one instanced draw for the whole UI: rounded rects (SDF), glyphs from an R8 atlas,
// and audio clip bodies (D49 view modes) drawn per pixel from precomputed per-slice analysis.
// Every instance carries its own clip rect, so nested scroll regions need no scissor batching.
struct Uniforms { viewport: vec2f, ramp_rows: vec2f, plot_xf: vec4f }; // plot_xf.w: R22 backdrop blur σ (px) // plot_xf: surface px → main px (x, y offset, 1/scale) // ramp_rows: LUT row for rainbow, spectrogram
@group(0) @binding(0) var<uniform> u: Uniforms;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;
// per slice: [peak | rms<<8 | centroid<<16, low | mid<<8 | high<<16]
@group(0) @binding(3) var<storage, read> summ: array<u32>;
// per slice: 64 log-frequency magnitudes (u8), 16 words
@group(0) @binding(4) var<storage, read> spec: array<u32>;
// 256 × rows RGBA8 colour ramps from design/tokens.json waveform presets (log-Hz axis)
@group(0) @binding(5) var ramp: texture_2d<f32>;
// R14 §6: per-frame plot samples (Kind.plot), y normalised 0 = top … 1 = bottom of the plot rect
@group(0) @binding(6) var<storage, read> plotd: array<f32>;
// R22 Liquid Glass (kind 14, docs/research/R22-liquid-glass.md): the scene behind the first glass
// instance (7), the same blurred at half resolution (8), and the measured profiles (9, glass_lut.zig)
@group(0) @binding(7) var bdrop: texture_2d<f32>;
@group(0) @binding(8) var bdropBlur: texture_2d<f32>;
@group(0) @binding(9) var<storage, read> glut: array<vec4f>;

struct VIn {
  @builtin(vertex_index) vi: u32,
  @location(0) rect: vec4f,   // x, y, w, h in physical px, top-left origin
  @location(1) uv: vec4f,     // glyphs: u0 v0 u1 v1 · audio: slice0, slice1, level base, level length
  @location(2) clip: vec4f,   // x0, y0, x1, y1 in px
  @location(3) color: vec4f,  // unorm8x4, straight alpha
  @location(4) kind: u32,     // low 8 bits: 0 rect, 1 glyph, 2..5 audio body (clip colour, rainbow, 3-band, spectrogram), 6 triangle, 7 segment, 8 vertical fade,
                              // 9 shape (rect SDF v2), 10 plot, 11 arc, 12 orb (D78); high bits: per-kind flags (src/ui/prim.zig)
  @location(5) radius: f32,
  @location(6) extra: f32,    // audio: waveform alpha
};

struct VOut {
  @builtin(position) pos: vec4f,
  @location(0) local: vec2f,
  @location(1) halfsz: vec2f, // NB: not "half" — naga v29 emits it unescaped into MSL
  @location(2) uv: vec2f,
  @location(3) color: vec4f,
  @location(4) clip: vec4f,
  @location(5) @interpolate(flat) kind: u32,
  @location(6) @interpolate(flat) radius: f32,
  @location(7) @interpolate(flat) prm: vec4f,
  @location(8) @interpolate(flat) extra: f32,
};

@vertex fn vs(in: VIn) -> VOut {
  let corner = vec2f(f32(in.vi & 1u), f32(in.vi >> 1u));
  let p = in.rect.xy + corner * in.rect.zw;
  var o: VOut;
  o.pos = vec4f(p.x / u.viewport.x * 2.0 - 1.0, 1.0 - p.y / u.viewport.y * 2.0, 0.0, 1.0);
  o.local = (corner - 0.5) * in.rect.zw;
  o.halfsz = in.rect.zw * 0.5;
  o.uv = mix(in.uv.xy, in.uv.zw, corner);
  o.color = in.color;
  o.clip = in.clip;
  o.kind = in.kind;
  o.radius = in.radius;
  o.prm = in.uv;
  o.extra = in.extra;
  return o;
}

fn rampAt(x: u32, row: f32) -> vec3f {
  return textureLoad(ramp, vec2u(min(x, 255u), u32(row)), 0).rgb;
}

// premultiplied "over"
fn over(dst: vec4f, c: vec3f, a: f32) -> vec4f {
  return vec4f(c * a + dst.rgb * (1.0 - a), a + dst.a * (1.0 - a));
}

fn audioBody(in: VOut) -> vec4f {
  let mode = (in.kind & 255u) - 2u;
  let w = in.halfsz * 2.0;
  // Console look: dot columns (flag bit 8, pitch in `radius` px). Each dot samples its column's centre.
  let dots = ((in.kind >> 8u) & 1u) == 1u && in.radius >= 2.0;
  var lx = in.local.x;
  var cell = vec2f(0.0);
  if (dots) {
    let pitch = in.radius;
    let col = floor((in.local.x + in.halfsz.x) / pitch);
    lx = (col + 0.5) * pitch - in.halfsz.x;
    let row = floor(abs(in.local.y) / pitch);
    cell = vec2f((in.local.x + in.halfsz.x) - (col + 0.5) * pitch, abs(in.local.y) - (row + 0.5) * pitch);
  }
  let fx = clamp(lx / w.x + 0.5, 0.0, 0.99999);
  let s = in.prm.x + fx * (in.prm.y - in.prm.x);
  let len = u32(in.prm.w);
  if (s < 0.0 || u32(s) >= len) { return vec4f(0.0); } // past the media's end: silence
  let idx = u32(in.prm.z) + u32(s);
  let hh = in.halfsz.y;
  let ypx = abs(in.local.y);
  let wa = in.extra;
  // clip gain and fades (flag bit 9): the amplitude scale in the high 16 bits, 1/4096 steps
  var amp = 1.0;
  if (((in.kind >> 9u) & 1u) == 1u) { amp = f32(in.kind >> 16u) / 4096.0; }
  var acc = vec4f(0.0);

  if (mode == 3u) { // spectrogram: log-frequency heat map, low at the bottom
    let bin = min(63u, u32(clamp(0.5 - in.local.y / w.y, 0.0, 0.9999) * 64.0));
    let word = spec[idx * 16u + bin / 4u];
    let m = (word >> ((bin % 4u) * 8u)) & 255u;
    let mf = f32(m) / 255.0;
    let a = smoothstep(0.12, 0.55, mf) * wa * min(amp, 1.0);
    return vec4f(rampAt(m, u.ramp_rows.y) * a, a);
  }

  let w0 = summ[idx * 2u];
  let peak = min(f32(w0 & 255u) / 255.0 * amp, 1.0) * hh;
  let rms = min(f32((w0 >> 8u) & 255u) / 255.0 * amp, 1.0) * hh;
  if (mode == 2u) { // 3-band: low / mid / high stacked layers (DJ-style), colours from the ramp
    let w1 = summ[idx * 2u + 1u];
    let lo = min(f32(w1 & 255u) / 255.0 * amp, 1.0) * hh;
    let mi = min(f32((w1 >> 8u) & 255u) / 255.0 * amp, 1.0) * hh;
    let hi = min(f32((w1 >> 16u) & 255u) / 255.0 * amp, 1.0) * hh;
    // ramp positions of 100 Hz, 1 kHz, 8 kHz on the 30 Hz–16 kHz log axis
    acc = over(acc, rampAt(49u, u.ramp_rows.x), clamp(lo - ypx + 0.5, 0.0, 1.0) * wa);
    acc = over(acc, rampAt(142u, u.ramp_rows.x), clamp(mi - ypx + 0.5, 0.0, 1.0) * wa);
    acc = over(acc, rampAt(227u, u.ramp_rows.x), clamp(hi - ypx + 0.5, 0.0, 1.0) * wa);
    return acc;
  }
  // clip colour (mode 0) or rainbow (mode 1): peak envelope + brighter RMS core
  var col = in.color.rgb;
  if (mode == 1u) { col = rampAt((w0 >> 16u) & 255u, u.ramp_rows.x); }
  if (dots) {
    let pitch = in.radius;
    let row = floor(abs(in.local.y) / pitch);
    let yc = (row + 0.5) * pitch;
    let dm = clamp(pitch * 0.34 - length(cell) + 0.5, 0.0, 1.0);
    if (yc > peak + 0.5 * pitch) { return vec4f(0.0); }
    let a = dm * wa * select(0.62, 1.0, yc <= rms + 0.5 * pitch);
    let c = select(col * 0.85, min(col * 1.15 + vec3f(0.06), vec3f(1.0)), yc <= rms + 0.5 * pitch);
    return vec4f(c * a, a);
  }
  if (((in.kind >> 10u) & 1u) == 1u) { // D192: only the outline (the edge follows the neighbours)
    let ds = abs(in.prm.y - in.prm.x) / w.x;
    let ia = u32(in.prm.z) + u32(clamp(s - ds, 0.0, f32(len - 1u)));
    let ib = u32(in.prm.z) + u32(clamp(s + ds, 0.0, f32(len - 1u)));
    let pa = min(f32(summ[ia * 2u] & 255u) / 255.0 * amp, 1.0) * hh;
    let pb = min(f32(summ[ib * 2u] & 255u) / 255.0 * amp, 1.0) * hh;
    let inner = min(peak, min(pa, pb)) - 1.25;
    let a = clamp(peak - ypx + 0.5, 0.0, 1.0) * clamp(ypx - inner + 0.5, 0.0, 1.0) * wa;
    return vec4f(in.color.rgb * a, a);
  }
  let ap = clamp(peak - ypx + 0.5, 0.0, 1.0);
  let ar = clamp(rms - ypx + 0.5, 0.0, 1.0);
  acc = over(acc, col * 0.78, ap * wa);
  acc = over(acc, min(col * 1.15 + vec3f(0.06), vec3f(1.0)), ar * wa);
  return acc;
}

// ---- R14 §6 primitives -------------------------------------------------------------------

// Signed distance to a box with per-corner shape: kinds 2 bits each (TL, TR, BR, BL; 0 square,
// 1 round, 2 chamfer), sizes per corner in px. y grows downwards.
fn sdShape(p: vec2f, hs: vec2f, kinds: u32, sizes: vec4f) -> f32 {
  var i = 0u;
  if (p.x >= 0.0) { i = select(2u, 1u, p.y < 0.0); } else { i = select(3u, 0u, p.y < 0.0); }
  let ck = (kinds >> (i * 2u)) & 3u;
  let k = clamp(sizes[i], 0.0, min(hs.x, hs.y));
  let q = abs(p) - hs;
  if (ck == 1u) {
    let q2 = q + vec2f(k);
    return length(max(q2, vec2f(0.0))) + min(max(q2.x, q2.y), 0.0) - k;
  }
  let db = length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0);
  if (ck == 2u) { return max(db, (q.x + q.y + k) * 0.70710678); }
  return db;
}

// Additive glow (alpha 0 under premultiplied One/OneMinusSrcAlpha = pure add): no blur pass.
fn glowAdd(c: vec3f, d: f32, radius: f32, strength: f32) -> vec4f {
  if (radius <= 0.0) { return vec4f(0.0); }
  let x = max(d, 0.0) / radius;
  let g = exp(-x * x * 3.0) * strength;
  return vec4f(c * g, 0.0);
}

fn segDist(p: vec2f, a: vec2f, b: vec2f) -> f32 {
  let ab = b - a;
  let t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-6), 0.0, 1.0);
  return length(p - (a + ab * t));
}

fn plotYAt(off: u32, n: u32, x: f32, stepx: f32, h: f32) -> f32 {
  let fi = clamp(x / stepx, 0.0, f32(n - 1u));
  let i = min(u32(fi), n - 2u);
  return mix(plotd[off + i], plotd[off + i + 1u], fi - f32(i)) * h;
}

// ---- D78 Alien Studio: Aero materials and the liquid orb -------------------------------------

fn hash21(q: vec2f) -> f32 {
  return fract(sin(dot(q, vec2f(127.1, 311.7))) * 43758.5453);
}

// glass (5): translucent, brighter top, sheen band over the top 42 %, white rim light.
// gel (6): glossy capsule: strong top-to-bottom gradient, highlight capsule, bottom inner light.
// bubble (7): sphere shading inside the shape (specular spot, bright rim, clear centre).
// `m` = strength 0..1, `d` = SDF distance (px, < 0 inside).
fn aeroMaterial(in: VOut, mat: u32, m: f32, d: f32, hs: vec2f, base: vec3f, alpha0: f32) -> vec4f {
  let q = clamp(in.local.y / (hs.y * 2.0) + 0.5, 0.0, 1.0); // 0 top .. 1 bottom
  var col = base;
  var alpha = alpha0;
  let white = vec3f(1.0);
  let inside = clamp(-d, 0.0, 1e4);
  if (mat == 5u) {
    col = mix(col, white, (1.0 - q) * 0.35 * m);
    let sheen = (1.0 - smoothstep(0.30, 0.46, q)) * 0.55 * m;
    col = mix(col, white, sheen);
    alpha = min(1.0, alpha + sheen * 0.35 * (alpha0 / max(in.color.a, 1e-3)));
    let rim = exp(-inside / 1.6) * 0.75 * m;
    col = mix(col, white, rim);
    let low = smoothstep(0.80, 1.0, q) * 0.25 * m; // sky inner glow at the bottom
    col = mix(col, vec3f(0.62, 0.86, 1.0), low);
  } else if (mat == 6u) {
    // Realistic Frutiger Aero glossy gel capsule: curved-dome light, upper meniscus, caustic bounce, subtle iridescence
    let r2 = min(hs.x, hs.y);
    let edge_d = clamp(inside / max(r2, 1.0), 0.0, 1.0);
    let rim = pow(1.0 - edge_d, 2.0);
    let fres = 0.04 + 0.96 * pow(rim, 2.8);
    let irid = 0.5 + 0.5 * sin(rim * 11.0 + q * 3.8 + vec3f(0.0, 2.094, 4.188));
    col = mix(col * (1.0 - 0.22 * m), min(col * 1.24 + vec3f(0.18), white), (1.0 - q) * 0.85 * m);
    let hx = abs(in.local.x) / max(hs.x - hs.y * 0.32, 1.0);
    let hl = (1.0 - smoothstep(0.28, 0.46, q)) * smoothstep(0.03, 0.12, q) * (1.0 - smoothstep(0.88, 1.0, hx)) * 0.68 * m;
    col = mix(col, white, hl);
    // Warm sunlit bottom caustic focus
    let caust = smoothstep(0.68, 0.98, q) * (1.0 - smoothstep(0.85, 1.0, hx)) * 0.48 * m;
    col = mix(col, min(col * 1.38 + vec3f(0.12, 0.26, 0.34), white), caust);
    // Fresnel grazing rim + soap-bubble thin-film edge shimmer
    let rim_glow = exp(-inside / 1.8) * m;
    col = mix(col, mix(white, irid, 0.42), rim_glow * (0.45 + 0.35 * fres));
  } else {
    // Realistic 3D refractive soap/water bubble: Fresnel shell, dual speculars, thin-film iridescence, bottom caustic
    let p = in.local / max(hs, vec2f(1.0));
    let rr = length(p);
    let nz = sqrt(max(0.02, 1.0 - min(rr * rr, 0.99)));
    let fres = 0.04 + 0.96 * pow(1.0 - nz, 3.2);
    let irid = 0.5 + 0.5 * sin(rr * 10.5 - p.y * 3.2 + vec3f(0.0, 2.094, 4.188));
    let spec1 = exp(-dot(p - vec2f(-0.34, -0.38), p - vec2f(-0.34, -0.38)) * 18.0) * 0.98 * m;
    let spec2 = exp(-dot(p - vec2f(0.30, 0.36), p - vec2f(0.30, 0.36)) * 28.0) * 0.45 * m;
    let rim = smoothstep(0.55, 1.0, rr);
    alpha = alpha0 * mix(0.16, 1.0, max(rim * 0.85, fres));
    col = mix(col, mix(col * 1.15 + vec3f(0.08, 0.22, 0.28), irid, 0.58), rim * m);
    col = mix(col, white, fres * 0.65 * m);
    col = mix(col, white, spec1 + spec2);
    alpha = min(1.0, alpha + (spec1 * 0.78 + spec2 * 0.35) * (alpha0 / max(in.color.a, 1e-3)));
    let caus = exp(-pow((p.y - 0.66) / 0.11, 2.0)) * (1.0 - smoothstep(0.22, 0.52, abs(p.x))) * 0.48 * m;
    col = mix(col, mix(white, irid, 0.3), caus);
  }
  return vec4f(col * alpha, alpha);
}

// Alien Studio Frutiger Aero curved-dome bubble rect (Kind.rect | 0x10000u).
// True 3D capsule normal field, Schlick Fresnel, curved meniscus specular, Beer-Lambert depth,
// bottom caustic focus, and subtle thin-film iridescence — keeping center text crisp >= 4.5:1.
fn aeroBubbleRect(in: VOut) -> vec4f {
  let hs = in.halfsz;
  let r = min(in.radius, min(hs.x, hs.y));
  let p = in.local;
  let q = abs(p) - hs + vec2f(r);
  let qo = max(q, vec2f(0.0));
  let outside = length(qo);
  let d = outside + min(max(q.x, q.y), 0.0) - r;
  let cov = clamp(0.5 - d, 0.0, 1.0);
  if (cov <= 0.0) { return vec4f(0.0); }

  let is_panel = (in.kind & 0x20000u) != 0u;
  // Outward 2D normal along the capsule contour
  var n2 = select(vec2f(0.0, 1.0), vec2f(1.0, 0.0), q.x > q.y);
  if (outside > 0.0001) { n2 = qo / outside; }
  n2 *= vec2f(select(-1.0, 1.0, p.x >= 0.0), select(-1.0, 1.0, p.y >= 0.0));

  let min_hs = max(min(hs.x, hs.y), 1.0);
  let inside_px = max(-d, 0.0);
  let depth = clamp(inside_px / min_hs, 0.0, 1.0);
  let rim = pow(1.0 - depth, select(1.75, 2.6, is_panel));
  let nz = sqrt(max(0.04, 1.0 - rim * rim * 0.90));
  let N = normalize(vec3f(n2 * rim * 0.88, nz));

  // Sunlit Frutiger Aero upper-left sky light
  let L = normalize(vec3f(-0.28, -0.78, 0.56));
  let H = normalize(L + vec3f(0.0, 0.0, 1.0));
  let fres = 0.04 + 0.96 * pow(1.0 - clamp(N.z, 0.0, 1.0), 3.4);
  let spec_dome = pow(max(dot(N, H), 0.0), 32.0);
  let qy = clamp(p.y / (hs.y * 2.0) + 0.5, 0.0, 1.0);

  // Subtle soap-bubble thin-film spectral iridescence along the grazing edge
  let irid = 0.5 + 0.5 * sin(rim * 11.5 + qy * 3.2 + vec3f(0.0, 2.094, 4.188));
  let white = vec3f(1.0);
  var col = in.color.rgb;
  var alpha = in.color.a;

  if (!is_panel) {
    // Rich Beer-Lambert internal depth: sunlit upper curve -> deep clear center -> luminous caustic belly
    let lum_shift = mix(1.14, 0.88, smoothstep(0.08, 0.62, qy));
    col = min(col * lum_shift, white);
    // Curved upper meniscus highlight (concentrated near top edge so center text stays super readable)
    let meniscus = smoothstep(0.02, 0.11, qy) * (1.0 - smoothstep(0.20, 0.38, qy)) * smoothstep(0.0, 2.2, inside_px);
    col = mix(col, white, meniscus * 0.30);
    // Off-axis water-droplet specular pin
    col = mix(col, white, spec_dome * 0.36);
    // Luminous colorful bottom caustic bounce
    let caust = smoothstep(0.68, 0.98, qy) * smoothstep(0.0, 0.45, rim + 0.18) * 0.34;
    let caust_c = min(col * 1.42 + vec3f(0.08, 0.24, 0.32), white);
    col = mix(col, caust_c, caust);
    // Crisp glass Fresnel rim + thin-film soap shimmer on the outer 2 px
    let edge_ring = exp(-inside_px / 1.9);
    let top_lit = 0.45 + 0.55 * clamp(-n2.y, 0.0, 1.0);
    let rim_col = mix(white, irid, 0.38);
    col = mix(col, rim_col, edge_ring * (0.34 + 0.42 * fres) * top_lit);
    // Gentle lower contact shade for tactile 3D lift
    col = col * (1.0 - 0.18 * clamp(n2.y, 0.0, 1.0) * exp(-inside_px / 2.2));
    alpha = min(1.0, alpha + edge_ring * 0.16 * in.color.a + spec_dome * 0.12 * in.color.a);
  } else {
    // Larger acrylic/glass bubble container: gentle curved top sheen + clean iridescent glass rim
    let edge_ring = exp(-inside_px / 2.4);
    let top_arc = (1.0 - smoothstep(0.0, 0.18, qy)) * 0.10;
    col = mix(col, white, top_arc);
    col = mix(col, mix(white, irid, 0.32), edge_ring * (0.24 + 0.26 * fres));
    let low_bounce = smoothstep(0.86, 1.0, qy) * 0.10;
    col = mix(col, vec3f(0.55, 0.92, 1.0), low_bounce);
  }

  let a = alpha * cov;
  return vec4f(clamp(col, vec3f(0.0), white) * a, a);
}

fn orbFrag(in: VOut) -> vec4f {
  let glow = f32((in.kind >> 16u) & 255u);
  let R = max(in.halfsz.x - glow, 1.0);
  let p = in.local / R;                 // unit disc, y down
  let rr = length(p);
  let style = (in.kind >> 8u) & 3u;    // 0 aero, 1 alien, 2 flat
  let strata = ((in.kind >> 10u) & 1u) == 1u;
  let wave = ((in.kind >> 11u) & 1u) == 1u;
  let level = in.prm.x;
  let tilt = in.prm.y;
  let time = in.prm.z;
  let swirl = in.prm.w;
  let off = u32(in.radius);
  let col = in.color.rgb;
  let white = vec3f(1.0);
  let disc = clamp((1.0 - rr) * R + 0.5, 0.0, 1.0);
  // outer rim glow (alien) / nothing outside
  if (disc <= 0.0) {
    if (style == 1u && glow > 0.0) { return glowAdd(col, (rr - 1.0) * R, glow, 0.7 * in.color.a); }
    return vec4f(0.0);
  }
  var core = vec4f(0.0);
  var col2 = col;
  var mixv = 0.0;
  var amp = 0.035;
  var nw = 0u;
  var ns = 0u;
  if (off >= 12u) {
    core = vec4f(plotd[off], plotd[off + 1u], plotd[off + 2u], plotd[off + 3u]);
    col2 = vec3f(plotd[off + 4u], plotd[off + 5u], plotd[off + 6u]);
    mixv = plotd[off + 7u];
    amp = plotd[off + 8u];
    nw = u32(plotd[off + 9u]);
    ns = u32(plotd[off + 10u]);
  }
  // empty glass interior
  var acc: vec4f;
  if (style == 0u) { acc = vec4f(mix(vec3f(0.86, 0.95, 1.0), vec3f(0.55, 0.80, 0.94), clamp(rr, 0.0, 1.0)) * 0.30, 0.30); }
  else if (style == 1u) { let c = mix(vec3f(0.04, 0.11, 0.16), vec3f(0.008, 0.027, 0.047), rr); acc = vec4f(c * 0.94, 0.94); }
  else { acc = vec4f(vec3f(0.075, 0.125, 0.17), 1.0); }
  // liquid surface: tilted line + idle swell + the live waveform
  let surf0 = 1.0 - 2.0 * clamp(level, 0.0, 1.0);
  var h = tan(clamp(tilt, -1.2, 1.2)) * p.x;
  if (style != 2u) { h = h + amp * sin(p.x * 6.2832 * 1.2 + time * 2.1) + amp * 0.4 * sin(p.x * 17.0 - time * 3.3); }
  if (wave && nw >= 2u && off >= 12u) {
    let fx = clamp((p.x * 0.5 + 0.5), 0.0, 1.0) * f32(nw - 1u);
    let i = min(u32(fx), nw - 2u);
    let sv = mix(plotd[off + 12u + i], plotd[off + 13u + i], fx - f32(i));
    h = h + sv * amp * 2.2;
  }
  let dist = (p.y - surf0 - h) * R; // > 0 under the surface (px)
  let liq = clamp(dist + 0.5, 0.0, 1.0);
  if (liq > 0.0) {
    let depth = clamp((p.y - surf0) / max(1.0 - surf0, 0.05), 0.0, 1.0);
    var lc = col;
    if (mixv > 0.0) { // two liquids marbling (A <-> B morph)
      let ang = atan2(p.y - 0.25, p.x);
      let mm = sin(ang * 3.0 + rr * 9.0 * (0.3 + swirl) - time * (0.5 + swirl * 2.0)) * 0.5 + 0.5;
      lc = mix(col, col2, clamp(mixv + (mm - 0.5) * (1.0 - abs(mixv * 2.0 - 1.0)) * 1.4, 0.0, 1.0));
    }
    if (strata && off >= 12u && ns > 0u) {
      let yb = (1.0 - p.y) * 0.5; // 0 bottom .. 1 top
      var cum = 0.0;
      let so = off + 12u + nw;
      for (var k = 0u; k < min(ns, 8u); k = k + 1u) {
        let fr = plotd[so + k * 4u + 3u];
        if (yb >= cum) { lc = vec3f(plotd[so + k * 4u], plotd[so + k * 4u + 1u], plotd[so + k * 4u + 2u]); }
        cum = cum + fr;
      }
    }
    if (style != 2u) {
      lc = mix(mix(lc, white, 0.35 * (1.0 - depth)), lc * 0.45, depth * 0.55);
      let ang2 = atan2(p.y - 0.35, p.x * 1.6);
      let streak = smoothstep(0.86, 1.0, sin(ang2 * 2.0 + rr * 10.0 - time * 1.5 * swirl)) * 0.16 * swirl;
      lc = mix(lc, white, streak);
      // bubbles rising through the liquid (hashed cells)
      let dens = in.extra;
      if (dens > 0.0) {
        let cs = 0.22;
        let qb = vec2f(p.x, p.y + time * 0.22) / cs;
        let id = floor(qb);
        let f = fract(qb) - 0.5;
        let h1 = hash21(id);
        if (h1 < dens) {
          let o2 = vec2f(hash21(id + 7.3), hash21(id + 1.9)) - 0.5;
          let br = 0.10 + 0.16 * hash21(id + 3.1);
          let bd = (length(f - o2 * 0.5) - br) * cs * R;
          let ring = clamp(1.2 - abs(bd + 0.6), 0.0, 1.0) * 0.75;
          let fill = clamp(-bd, 0.0, 1.0) * 0.18;
          lc = mix(lc, white, max(ring, fill));
        }
      }
      if (style == 1u && u32(in.pos.y) % 3u == 0u) { lc = lc * 0.86; }
    }
    acc = over(acc, lc, liq);
    // surface highlight line
    let sl = clamp(1.4 - abs(dist), 0.0, 1.0) * select(0.85, 0.55, style == 2u);
    acc = over(acc, white, sl);
  }
  // core glow (pitch / key)
  if (core.a > 0.0 && style != 2u) {
    let cd = p - vec2f(0.0, 0.2);
    let g = exp(-dot(cd, cd) * 7.0) * core.a;
    acc = vec4f(acc.rgb + core.rgb * g, acc.a);
  }
  if (style == 2u) {
    let ring = clamp(1.6 - abs((rr - 1.0) * R + 1.0), 0.0, 1.0);
    acc = over(acc, col, ring);
    return acc * disc;
  }
  // glass: specular, highlight, rim, bottom refraction glow, caustic rings
  let sp = p - vec2f(-0.38, -0.45);
  acc = over(acc, white, exp(-dot(sp, sp) * 9.0) * 0.55);
  let hp = (p - vec2f(-0.32, -0.58)) / vec2f(0.32, 0.13);
  acc = over(acc, white, clamp((1.0 - length(hp)) * 3.0, 0.0, 1.0) * 0.6);
  let rimc = select(white, col, style == 1u);
  acc = over(acc, rimc, smoothstep(0.80, 1.0, rr) * select(0.55, 0.7, style == 1u));
  acc = over(acc, rimc, clamp(1.4 - abs((rr - 1.0) * R + 0.8), 0.0, 1.0) * 0.9);
  let bg = (p - vec2f(0.0, 0.78)) / vec2f(0.45, 0.12);
  acc = vec4f(acc.rgb + col * 0.30 * clamp(1.0 - length(bg), 0.0, 1.0), acc.a);
  if (style == 0u) {
    let cp = (p - vec2f(0.0, 0.55)) / vec2f(0.22, 0.06);
    acc = over(acc, white, clamp(1.0 - abs(length(cp) - 1.0) * 6.0, 0.0, 1.0) * 0.25);
  }
  return acc * disc * in.color.a;
}


// ---- D165 Specimen: the 3D orb (OrbLook.sphere, style 3) ------------------------------------
// A real sphere, not a disc: per pixel the view ray crosses a glass shell (Fresnel reflection of
// a soft workshop environment, two speculars, rim), then an inner sphere of radius 0.93 holding
// liquid under a tilted plane seen from a camera pitched 0.38 rad down. The ray's path length in
// the liquid gives Beer-Lambert absorption and emissive volume glow; where the ray meets the
// plane first we see the liquid's top surface (its own Fresnel + waves). The interior is looked
// up through a refraction offset, bubbles drift in the volume, strata follow the liquid height.
// Below the sphere (inside the glow padding) a contact shadow and a focused caustic.
// kind bits 12-13: pass (0 whole orb, 1 body only, 2 glass shell only) so a scene can sit inside.
fn envLight(r: vec3f, tint: vec3f) -> vec3f {
  // warm ceiling, dark walls, an ember-lit floor, one soft window box up-left
  let up = clamp(r.y, -1.0, 1.0);
  var c = mix(vec3f(0.10, 0.07, 0.05), vec3f(0.95, 0.86, 0.70), smoothstep(0.0, 0.9, up));
  c = mix(c, tint * 0.55 + vec3f(0.12, 0.05, 0.02), smoothstep(0.0, -0.8, up));
  let wq = (r.xy - vec2f(-0.48, 0.55)) / vec2f(0.22, 0.16);
  let win = clamp(1.0 - max(abs(wq.x), abs(wq.y)), 0.0, 1.0);
  c = c + vec3f(1.0, 0.97, 0.9) * smoothstep(0.0, 0.25, win) * 1.6;
  return c;
}
fn sphereFrag(in: VOut) -> vec4f {
  let glow = f32((in.kind >> 16u) & 255u);
  let R = max(in.halfsz.x - glow, 1.0);
  let p = in.local / R;
  let v = vec2f(p.x, -p.y);
  let rr = length(v);
  let opass = (in.kind >> 12u) & 3u;
  let strata = ((in.kind >> 10u) & 1u) == 1u;
  let wave = ((in.kind >> 11u) & 1u) == 1u;
  let level = in.prm.x;
  let tilt = in.prm.y;
  let time = in.prm.z;
  let swirl = in.prm.w;
  let off = u32(in.radius);
  let col = in.color.rgb;
  let white = vec3f(1.0);
  var core = vec4f(0.0);
  var col2 = col;
  var mixv = 0.0;
  var amp = 0.035;
  var nw = 0u;
  var ns = 0u;
  if (off >= 12u) {
    core = vec4f(plotd[off], plotd[off + 1u], plotd[off + 2u], plotd[off + 3u]);
    col2 = vec3f(plotd[off + 4u], plotd[off + 5u], plotd[off + 6u]);
    mixv = plotd[off + 7u];
    amp = plotd[off + 8u];
    nw = u32(plotd[off + 9u]);
    ns = u32(plotd[off + 10u]);
  }
  // ---- outside: contact shadow + caustic on the surface below (body pass only)
  if (rr > 1.0) {
    if (opass == 2u || glow <= 0.0) { return vec4f(0.0); }
    let sq = (v - vec2f(0.0, -1.06)) / vec2f(0.95, 0.16);
    let sh = exp(-dot(sq, sq) * 1.6) * 0.55;
    let cq = (v - vec2f(0.10, -1.03)) / vec2f(0.34, 0.06);
    let ca = exp(-dot(cq, cq) * 2.2) * 0.85;
    var o = vec4f(0.0, 0.0, 0.0, sh * in.color.a);
    o = vec4f(o.rgb + mix(col, white, 0.45) * ca * in.color.a, o.a);
    let halo = glowAdd(col, (rr - 1.0) * R, glow * 0.6, 0.22 * in.color.a);
    return o + halo;
  }
  let disc = clamp((1.0 - rr) * R + 0.5, 0.0, 1.0);
  let z = sqrt(max(0.0, 1.0 - rr * rr));
  let N = vec3f(v, z);
  let V = vec3f(0.0, 0.0, 1.0);
  let Rv = reflect(-V, N);
  let fres = 0.04 + 0.96 * pow(1.0 - z, 5.0);
  let L1 = normalize(vec3f(-0.5, 0.62, 0.62));
  let L2 = normalize(vec3f(0.75, -0.2, 0.55));
  let spec = pow(max(dot(Rv, L1), 0.0), 120.0) * 2.2 + pow(max(dot(Rv, L1), 0.0), 12.0) * 0.18 + pow(max(dot(Rv, L2), 0.0), 40.0) * 0.4;
  // ---- interior (body)
  var acc = vec4f(0.0);
  if (opass != 2u) {
    // the back wall of the glass, seen through: dark, warm, lit at the bottom by the liquid
    // the far wall: the workshop seen through glass, dim and warm, a soft refracted window
    let bw = (v - vec2f(0.30, -0.35)) / vec2f(0.34, 0.24);
    let wall = mix(vec3f(0.20, 0.14, 0.10), col * 0.55 + vec3f(0.10, 0.10, 0.10), 0.6);
    let back = mix(wall, wall * 0.3, rr) + vec3f(0.35, 0.30, 0.24) * clamp(1.0 - length(bw), 0.0, 1.0) * 0.6;
    acc = vec4f(back * 0.62, 0.62);
    // refraction: the interior is seen pulled toward the centre near the rim
    let vi = v * (1.0 - 0.16 * (1.0 - z));
    let ri = 0.93;
    let r2 = dot(vi, vi);
    if (r2 < ri * ri) {
      let zi = sqrt(ri * ri - r2);
      let pa = 0.38;
      let ca2 = cos(pa);
      let sa2 = sin(pa);
      // the liquid surface height (world up), with a gentle swell and the live waveform
      var Lh = (2.0 * clamp(level, 0.0, 1.0) - 1.0) * ri;
      var wv = amp * sin(vi.x * 6.2832 * 1.1 + time * 2.0) + amp * 0.4 * sin(vi.x * 15.0 - time * 3.1);
      if (wave && nw >= 2u && off >= 12u) {
        let fx = clamp((vi.x * 0.5 + 0.5), 0.0, 1.0) * f32(nw - 1u);
        let i = min(u32(fx), nw - 2u);
        wv = wv + mix(plotd[off + 12u + i], plotd[off + 13u + i], fx - f32(i)) * amp * 2.2;
      }
      Lh = Lh + wv;
      let tx = tan(clamp(tilt, -1.0, 1.0));
      // h(z) = vi.y cos a + z sin a - tx x  ; liquid where h < Lh  =>  z < zc
      let zc = (Lh - vi.y * ca2 + tx * vi.x) / sa2;
      let zfront = min(zi, zc);
      let len = max(0.0, zfront + zi);
      if (len > 0.0) {
        // liquid colour (A/B marbling, strata by height)
        var lc = col;
        if (mixv > 0.0) {
          let ang = atan2(vi.y + 0.25, vi.x);
          let mm = sin(ang * 3.0 + length(vi) * 9.0 * (0.3 + swirl) - time * (0.5 + swirl * 2.0)) * 0.5 + 0.5;
          lc = mix(col, col2, clamp(mixv + (mm - 0.5) * (1.0 - abs(mixv * 2.0 - 1.0)) * 1.4, 0.0, 1.0));
        }
        let hEntry = vi.y * ca2 + zfront * sa2 - tx * vi.x;
        if (strata && off >= 12u && ns > 0u) {
          let yb = clamp((hEntry + ri) / (2.0 * ri), 0.0, 1.0);
          var cum = 0.0;
          let so = off + 12u + nw;
          for (var k = 0u; k < min(ns, 8u); k = k + 1u) {
            let fr = plotd[so + k * 4u + 3u];
            if (yb >= cum) { lc = vec3f(plotd[so + k * 4u], plotd[so + k * 4u + 1u], plotd[so + k * 4u + 2u]); }
            cum = cum + fr;
          }
        }
        let thick = len / (2.0 * ri);
        let absorb = 1.0 - exp(-thick * 3.2);
        // lit from above: brighter just under the surface, deeper = darker and more saturated
        let under = clamp((Lh - hEntry) / (2.0 * ri), 0.0, 1.0);
        var body = mix(lc * 1.25 + vec3f(0.06), lc * 0.38, under);
        // the liquid is a volume: diffuse light on the inner sphere where the ray enters it,
        // darker toward the silhouette, a warm subsurface glow from below
        let nIn = normalize(vec3f(vi, max(zfront, 0.0) + 0.05));
        let dif = 0.45 + 0.75 * max(dot(nIn, L1), 0.0);
        let sil = pow(clamp(zfront / ri, 0.0, 1.0), 0.6);
        body = body * dif * (0.45 + 0.65 * sil) * (0.75 + 0.6 * absorb);
        body = body + lc * 0.35 * smoothstep(0.2, -0.9, vi.y) * (1.0 - sil * 0.5);
        // swirl streaks and drifting bubbles in the volume
        let ang2 = atan2(vi.y + 0.35, vi.x * 1.6);
        body = mix(body, white, smoothstep(0.86, 1.0, sin(ang2 * 2.0 + length(vi) * 10.0 - time * 1.5 * swirl)) * 0.16 * swirl);
        let dens = in.extra;
        if (dens > 0.0) {
          for (var ly = 0u; ly < 2u; ly = ly + 1u) {
            let cs = 0.20 + 0.08 * f32(ly);
            let par = 1.0 + 0.15 * f32(ly);
            let qb = vec2f(vi.x * par, -vi.y * par + time * (0.18 + 0.06 * f32(ly))) / cs;
            let id = floor(qb) + f32(ly) * 13.0;
            let f = fract(qb) - 0.5;
            if (hash21(id) < dens) {
              let o2 = vec2f(hash21(id + 7.3), hash21(id + 1.9)) - 0.5;
              let br = 0.08 + 0.14 * hash21(id + 3.1);
              let q = f - o2 * 0.5;
              let bd = (length(q) - br) * cs * R;
              let ring = clamp(1.2 - abs(bd + 0.6), 0.0, 1.0) * 0.6;
              let hl = exp(-dot(q + vec2f(br * 0.4, br * 0.4), q + vec2f(br * 0.4, br * 0.4)) / (br * br * 0.08)) * 0.8;
              body = mix(body, white, clamp(max(ring, hl) * select(1.0, 0.6, ly == 1u), 0.0, 1.0));
            }
          }
        }
        var la = 0.35 + 0.65 * absorb;
        if (zc < zi) {
          // we look at the top surface: its own Fresnel reflection of the ceiling
          let sn = normalize(vec3f(-tx * 0.3, ca2, sa2));
          let sf = 0.02 + 0.98 * pow(1.0 - max(dot(sn, V), 0.0), 5.0);
          // the top of the liquid: lighter, a little of the ceiling in it, ripples of light
          let rip = 0.5 + 0.5 * sin(vi.x * 18.0 + zc * 9.0 + time * 1.3);
          var top = mix(lc * 1.45 + vec3f(0.12), envLight(reflect(-V, sn), col), 0.22 + sf);
          top = top * (0.85 + 0.25 * rip);
          body = top;
          la = max(la, 0.92);
          // the meniscus: a bright line where the surface meets the front glass, dark at the back
          let front = clamp(1.0 - (zi - zc) * R * 0.35, 0.0, 1.0);
          let back = clamp(1.0 - (zc + zi) * R * 0.35, 0.0, 1.0);
          body = mix(body, white, front * 0.7);
          body = mix(body, lc * 0.3, back * 0.6);
        }
        // light the glass bottom with the liquid's colour (internal glow)
        acc = over(acc, body, la);
      }
      // core glow (pitch / key)
      if (core.a > 0.0) {
        let cd = vi - vec2f(0.0, -0.2);
        let g = exp(-dot(cd, cd) * 6.0) * core.a;
        acc = vec4f(acc.rgb + core.rgb * g * 0.9, acc.a);
      }
    }
    // glass thickness at the rim (darker, coloured)
    acc = over(acc, col * 0.25, smoothstep(0.86, 1.0, rr) * 0.55);
    if (opass == 1u) { return acc * disc * in.color.a; }
  }
  // ---- the glass shell: Fresnel reflection, speculars, rim light, bottom caustic inside
  let env = envLight(Rv, col);
  var shell = vec4f(env * fres * 1.15, min(1.0, fres * 1.15));
  shell = vec4f(shell.rgb + vec3f(1.0, 0.97, 0.92) * spec, min(1.0, shell.a + spec));
  let rim = smoothstep(0.90, 1.0, rr);
  shell = vec4f(shell.rgb + mix(col, white, 0.5) * rim * 0.35, min(1.0, shell.a + rim * 0.25));
  let bq = (v - vec2f(0.05, -0.80)) / vec2f(0.42, 0.10);
  let bc = clamp(1.0 - length(bq), 0.0, 1.0);
  shell = vec4f(shell.rgb + mix(col, white, 0.6) * bc * 0.5, min(1.0, shell.a + bc * 0.2));
  let o = vec4f(acc.rgb * (1.0 - shell.a) + shell.rgb, acc.a + shell.a * (1.0 - acc.a));
  return o * disc * in.color.a;
}

// ---- D164 Athanor: hand-painted materials ------------------------------------------------------
fn vnoise(q: vec2f) -> f32 {
  let i = floor(q);
  let f = fract(q);
  let u2 = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash21(i), hash21(i + vec2f(1.0, 0.0)), u2.x), mix(hash21(i + vec2f(0.0, 1.0)), hash21(i + vec2f(1.0, 1.0)), u2.x), u2.y);
}
fn fbm2(q: vec2f) -> f32 {
  return vnoise(q) * 0.5 + vnoise(q * 2.03 + 17.0) * 0.28 + vnoise(q * 4.1 + 3.0) * 0.14 + vnoise(q * 8.3 + 9.0) * 0.08;
}
// watercolour (9): a wash with blooms, pigment pooling at the edge, granulation; m = wetness.
// paper (10): cold-press paper: fibre noise, tooth, a warm vignette; m = tooth strength.
fn paintMaterial(in: VOut, mat: u32, m: f32, d: f32, hs: vec2f, base: vec3f, alpha0: f32) -> vec4f {
  let q = in.pos.xy;
  if (mat == 9u) {
    let seed = vec2f(f32(in.kind & 0xff00u) * 0.001, base.r * 13.0 + base.g * 7.0);
    let bloom = fbm2(q / 46.0 + seed);
    let fine = vnoise(q / 2.2 + seed * 3.0);
    // wobbly edge: the wash stops short where the noise is low
    let edge_n = (fbm2(q / 18.0 + seed + 5.0) - 0.5) * 9.0 * (0.5 + m);
    let dd = d + edge_n;
    let a = clamp(0.5 - dd, 0.0, 1.0);
    if (a <= 0.0) { return vec4f(0.0); }
    let pool = exp(-max(-dd, 0.0) / 3.5) * 0.55;          // dark pigment rim
    var c = base * (0.78 + 0.45 * bloom) ;
    c = mix(c, base * 0.55, pool);
    c = c * (0.94 + 0.12 * fine);
    var al = alpha0 * a * (0.62 + 0.38 * bloom + pool * 0.6);
    al = min(al, 1.0);
    return vec4f(c * al, al);
  }
  // paper
  let a = clamp(0.5 - d, 0.0, 1.0);
  let fib = fbm2(q / 3.0) * 0.6 + fbm2(vec2f(q.x / 40.0, q.y / 3.0)) * 0.4;
  let tooth = vnoise(q / 1.6);
  let vig = clamp(length(in.local / max(hs, vec2f(1.0))), 0.0, 1.5);
  var c = base * (0.93 + 0.10 * fib - 0.05 * tooth * m);
  c = c * (1.0 - 0.22 * smoothstep(0.55, 1.4, vig));
  let blot = smoothstep(0.62, 0.80, fbm2(q / 140.0 + 31.0)) * 0.10;
  c = c * (1.0 - blot);
  let al = alpha0 * a;
  return vec4f(c * al, al);
}

// ---- D107/D108 3MAGIC: isometric pixel-art prism per tile element ---------------------------
// uv = (hw px: half width of the top diamond, side px: height of the side faces, art px size,
// edge mask 0..15); color = body; extra = accent rgb24 (water, copper, light stripe);
// kind bits 8-11 shape (0 slab, 1 channel, 2 cable, 3 module box, 4 dam), 12 ghost, 13 invalid,
// 14 moss, 16-17 uphill view edge (0 n, 1 e, 2 s, 3 w), 18 ramp (radius = rise px: the top face
// climbs that much toward the uphill edge), 19 lift (chain bars on the climb).
// A ramp is solved per screen column: the visible point is the front-most footprint point whose
// vertical span [ramp top, base] covers the pixel. Everything is quantised to the art-pixel grid and shaded by ordered dithering.
fn bayer4(p: vec2f) -> f32 {
  let i = (u32(p.x) & 3u) + (u32(p.y) & 3u) * 4u;
  var m = array<f32, 16>(0., 8., 2., 10., 12., 4., 14., 6., 3., 11., 1., 9., 15., 7., 13., 5.);
  return (m[i] + 0.5) / 16.0;
}
fn isoFrag(in: VOut) -> vec4f {
  let hw = in.prm.x;
  let side = in.prm.y;
  let ap = max(in.prm.z, 1.0);
  let mask = u32(in.prm.w);
  let shape = (in.kind >> 8u) & 15u;
  let ghost = ((in.kind >> 12u) & 1u) == 1u;
  let bad = ((in.kind >> 13u) & 1u) == 1u;
  let moss = ((in.kind >> 14u) & 1u) == 1u;
  let cell = floor((in.local + in.halfsz) / ap);
  let q = (cell + 0.5) * ap;
  let sx = q.x - hw;
  let sy = q.y;
  let acc_u = u32(in.extra);
  let acc = vec3f(f32((acc_u >> 16u) & 255u), f32((acc_u >> 8u) & 255u), f32(acc_u & 255u)) / 255.0;
  let n = hash21(floor(in.pos.xy / ap));
  var col = in.color.rgb;
  var a = 1.0;
  var lvl = 1.0;
  let edge_px = ap * 1.2;
  let ramp = ((in.kind >> 18u) & 1u) == 1u;
  let lift = ((in.kind >> 19u) & 1u) == 1u;
  let vd = (in.kind >> 16u) & 3u;
  var face = 0u; // 1 top, 2 side
  var u = 0.0;
  var v = 0.0;
  var below = 0.0; // side: px under the side's top edge
  var above = 0.0; // side: px over the side's bottom edge
  var rt = 0.0; // ramp: progress toward the uphill edge
  if (ramp) {
    let R = in.radius;
    let k = sx / hw;
    let ak = abs(k);
    if (ak <= 1.0) {
      var tc = 0.0; var tu = 0.0; var tv = 0.0;
      if (vd == 0u) { tc = 1.0; tv = -1.0; } else if (vd == 1u) { tu = 1.0; } else if (vd == 2u) { tv = 1.0; } else { tc = 1.0; tu = -1.0; }
      let u0 = (ak + k) * 0.5;
      let v0 = (ak - k) * 0.5;
      let t0 = tc + tu * u0 + tv * v0;
      let t1 = (tu + tv) * (1.0 - ak);
      let a0 = R + hw * 0.5 * ak - R * t0;
      let b0 = hw * (1.0 - ak) - R * t1;
      let c0 = side + R + hw * 0.5 * ak;
      let d0 = hw * (1.0 - ak);
      var lo = 0.0;
      var hi = 1.0;
      var ok = true;
      if (b0 > 1e-4) { hi = min(hi, (sy - a0) / b0); } else if (b0 < -1e-4) { lo = max(lo, (sy - a0) / b0); } else if (a0 > sy) { ok = false; }
      if (d0 > 1e-4) { lo = max(lo, (sy - c0) / d0); } else if (c0 < sy) { ok = false; }
      if (ok && lo <= hi) {
        let s = hi;
        let syt = a0 + b0 * s;
        if (s < 0.999 || sy - syt < ap) {
          face = 1u;
          u = u0 + s * (1.0 - ak);
          v = v0 + s * (1.0 - ak);
          rt = t0 + t1 * s;
        } else {
          face = 2u;
          below = sy - syt;
          above = c0 + d0 - sy;
        }
      }
    }
  } else {
    let dtop = abs(sx) / hw + abs(sy - hw * 0.5) / (hw * 0.5);
    let ye = hw - abs(sx) * 0.5;
    if (dtop <= 1.0) {
      face = 1u;
      u = (sy / (hw * 0.5) + sx / hw) * 0.5;
      v = (sy / (hw * 0.5) - sx / hw) * 0.5;
    } else if (sy >= ye && sy <= ye + side && abs(sx) <= hw) {
      face = 2u;
      below = sy - ye;
      above = ye + side - sy;
    }
  }
  if (face == 1u) {
    let dtop = abs(u - v) + abs(u + v - 1.0);
    lvl = 1.0 - 0.10 * (u + v);
    if (ramp) { lvl = lvl * select(0.86, 1.12, vd == 0u || vd == 3u); }
    let g = ap / (hw * 1.0);
    if (shape == 0u || shape == 1u) { if (u < g || v < g) { lvl = lvl * 0.78; } }
    if (moss && n < 0.12) { col = mix(col, vec3f(0.29, 0.48, 0.22), 0.8); }
    if (shape == 1u) {
      let w = 0.27;
      var wet = abs(u - 0.5) < w && abs(v - 0.5) < w;
      if ((mask & 1u) != 0u && abs(u - 0.5) < w && v < 0.5) { wet = true; }
      if ((mask & 2u) != 0u && abs(v - 0.5) < w && u > 0.5) { wet = true; }
      if ((mask & 4u) != 0u && abs(u - 0.5) < w && v > 0.5) { wet = true; }
      if ((mask & 8u) != 0u && abs(v - 0.5) < w && u < 0.5) { wet = true; }
      if (wet) { col = acc; lvl = 0.9 + select(0.0, 0.35, n > 0.93); }
      if (lift && fract(rt * 5.0) < 0.32 && abs(select(u, v, vd == 0u || vd == 2u) - 0.5) < 0.36) { col = vec3f(0.42, 0.40, 0.46); lvl = select(0.8, 1.1, wet); }
    } else if (shape == 2u) {
      let w = 0.075;
      var on = abs(u - 0.5) < w * 1.6 && abs(v - 0.5) < w * 1.6;
      if ((mask & 1u) != 0u && abs(u - 0.5) < w && v < 0.5) { on = true; }
      if ((mask & 2u) != 0u && abs(v - 0.5) < w && u > 0.5) { on = true; }
      if ((mask & 4u) != 0u && abs(u - 0.5) < w && v > 0.5) { on = true; }
      if ((mask & 8u) != 0u && abs(v - 0.5) < w && u < 0.5) { on = true; }
      if (!on) { return vec4f(0.0); }
      col = acc;
      lvl = select(0.8, 1.15, (abs(u - 0.5) + abs(v - 0.5)) < 0.12 || n > 0.8);
    } else if (shape == 3u) {
      if (abs(u - 0.5) < 0.2 && abs(v - 0.5) < 0.2) { col = acc; lvl = 1.2; }
    } else if (shape == 4u) {
      if (fract(u * 3.0) < 0.12 || fract(v * 3.0) < 0.12) { lvl = 0.7; }
    }
    if (1.0 - dtop < edge_px / hw) { lvl = lvl * 0.6; }
  } else if (face == 2u) {
    if (shape == 2u) { return vec4f(0.0); }
    lvl = select(0.55, 0.74, sx < 0.0);
    if (above < edge_px || abs(sx) < ap * 0.6) { lvl = lvl * 0.62; }
    if (ramp && below < edge_px) { lvl = lvl * 1.25; }
    if (lift && below < ap * 2.0 && fract(sx / (ap * 3.0)) < 0.5) { col = vec3f(0.42, 0.40, 0.46); }
    if (shape == 4u && fract(below / (ap * 3.0)) < 0.34) { lvl = lvl * 0.8; }
    if (shape == 3u && sx > 0.0 && below < ap * 3.0 && below > ap) { col = acc; lvl = 1.25; }
    if (moss && n < 0.08 && below < ap * 4.0) { col = mix(col, vec3f(0.24, 0.40, 0.20), 0.8); }
  } else {
    return vec4f(0.0);
  }
  // ordered-dither the light into 5 levels, plus a little per-pixel grain
  let l5 = (lvl + (n - 0.5) * 0.06) * 4.0;
  let lq = (floor(l5) + select(0.0, 1.0, fract(l5) > bayer4(cell))) / 4.0;
  col = col * lq;
  if (ghost) { a = 0.55; col = mix(col, vec3f(0.55, 0.95, 0.75), 0.35); }
  if (bad) { col = mix(col, vec3f(1.0, 0.25, 0.2), 0.6); }
  a = a * in.color.a;
  return vec4f(col * a, a);
}

fn shapeFrag(in: VOut) -> vec4f {
  let glow = f32((in.kind >> 16u) & 255u);
  let hs = max(in.halfsz - vec2f(glow), vec2f(0.5));
  let d = sdShape(in.local, hs, (in.kind >> 8u) & 255u, in.prm);
  let sw = in.radius;
  var dd = d;
  if (sw > 0.0) { dd = abs(d + sw * 0.5) - sw * 0.5; }
  let a = clamp(0.5 - dd, 0.0, 1.0);
  var col = in.color.rgb;
  let mat = (in.kind >> 24u) & 15u;
  let m = in.extra;
  if (mat == 1u) { // vertical gradient: brighter top, darker bottom
    let q = clamp(in.local.y / (hs.y * 2.0) + 0.5, 0.0, 1.0);
    col = col * (1.0 + m * (0.5 - q) * 2.0);
  } else if (mat == 2u) { // scanlines every 3 px
    if (u32(in.pos.y) % 3u == 0u) { col = col * (1.0 - m); }
  } else if (mat == 3u) { // dot grid every 4 px
    if (u32(in.pos.x) % 4u == 0u && u32(in.pos.y) % 4u == 0u) { col = min(col + vec3f(m), vec3f(1.0)); }
  } else if (mat == 4u) { // line grid every 16 px
    if (u32(in.pos.x) % 16u == 0u || u32(in.pos.y) % 16u == 0u) { col = min(col + vec3f(m), vec3f(1.0)); }
  } else if (mat == 8u) { // D78 soft drop shadow: Gaussian falloff over the glow radius, no rim
    let sa = in.color.a * select(exp(-pow(max(d, 0.0) / max(glow, 1.0), 2.0) * 2.5), 1.0, d <= 0.0);
    return vec4f(in.color.rgb * sa, sa);
  }
  var alpha = in.color.a * a;
  if (mat >= 5u && mat <= 7u) { return aeroMaterial(in, mat, m, d, hs, col, alpha); }
  if (mat == 9u || mat == 10u) { return paintMaterial(in, mat, m, d, hs, col, in.color.a); }
  var o = vec4f(col * alpha, alpha);
  if (glow > 0.0) { o = o + glowAdd(in.color.rgb, dd, glow, 0.55 * in.color.a * (1.0 - a)); }
  return o;
}

fn plotFrag(in: VOut) -> vec4f {
  // samples at prm.x; 4 floats before them: plot area x0, y0, w, h in px. The quad may be a
  // tight chunk of the curve (CPU side), so geometry comes from the header, not the quad.
  let glow = f32((in.kind >> 16u) & 255u);
  let mode = (in.kind >> 8u) & 15u;
  let no_line = ((in.kind >> 12u) & 1u) == 1u;
  let hw = in.radius * u.plot_xf.z;
  let off = u32(in.prm.x);
  let n = u32(in.prm.y);
  if (n < 2u || off < 4u) { return vec4f(0.0); }
  let p = in.pos.xy * u.plot_xf.z + u.plot_xf.xy - vec2f(plotd[off - 4u], plotd[off - 3u]); // plot-local main-window px
  let W = plotd[off - 2u];
  let H = plotd[off - 1u];
  let stepx = W / f32(n - 1u);
  let c = in.color;
  if (mode == 3u || mode == 5u) { // LED cells (3: lit from the floor, 5: hanging from the top)
    if (p.x < 0.0 || p.y < 0.0 || p.x >= W || p.y >= H) { return vec4f(0.0); }
    let cw = max(in.prm.z, 2.0);
    let ch = max(in.prm.w, 2.0);
    let ci = floor(p.x / cw);
    let cx = (ci + 0.5) * cw;
    if (cx > W) { return vec4f(0.0); }
    let yb = select(H - p.y, p.y, mode == 5u); // distance from the anchored edge
    let cj = floor(yb / ch);
    let gap = max(1.0, floor(cw * 0.2));
    let fx = p.x - ci * cw;
    let fy = yb - cj * ch;
    if (fx >= cw - gap || fy >= ch - gap) { return vec4f(0.0); }
    let v = plotYAt(off, n, cx, stepx, H);
    let lvl = select(H - v, v, mode == 5u); // lit extent from the anchored edge
    let lit = (cj + 0.5) * ch <= lvl;
    let a = select(in.extra, 1.0, lit) * c.a;
    return vec4f(c.rgb * a, a);
  }
  if (mode == 4u) { // dotted curve: dots every prm.z px along x, radius = hw
    let pitch = max(in.prm.z, 2.0);
    var best = 1e9;
    let k0 = floor(p.x / pitch);
    for (var k = k0 - 1.0; k <= k0 + 1.0; k = k + 1.0) {
      let xk = k * pitch;
      if (xk < -0.5 || xk > W + 0.5) { continue; }
      best = min(best, length(p - vec2f(xk, plotYAt(off, n, xk, stepx, H))));
    }
    let d = best - hw;
    let a = clamp(0.5 - d, 0.0, 1.0) * c.a;
    return vec4f(c.rgb * a, a) + glowAdd(c.rgb, d, glow, 0.6 * c.a * (1.0 - a));
  }
  var o = vec4f(0.0);
  let yv = plotYAt(off, n, clamp(p.x, 0.0, W), stepx, H);
  if (p.x >= 0.0 && p.x <= W && in.extra > 0.0) {
    if (mode == 1u && p.y > yv && p.y <= H) { // fill to the floor, fading out
      let fa = in.extra * mix(1.0, 0.12, clamp((p.y - yv) / max(H - yv, 1.0), 0.0, 1.0)) * c.a;
      o = vec4f(c.rgb * fa, fa);
    } else if (mode == 2u && p.y < yv && p.y >= 0.0) { // fill from the top (gain reduction)
      let fa = in.extra * mix(1.0, 0.12, clamp((yv - p.y) / max(yv, 1.0), 0.0, 1.0)) * c.a;
      o = vec4f(c.rgb * fa, fa);
    }
  }
  if (no_line) { return o; }
  let fi = i32(floor(p.x / stepx));
  let K = min(i32(ceil((hw + glow + 1.0) / stepx)) + 1, 24);
  var d = 1e9;
  for (var j = fi - K; j <= fi + K; j = j + 1) {
    if (j < 0 || j > i32(n) - 2) { continue; }
    let i = u32(j);
    let a = vec2f(f32(i) * stepx, plotd[off + i] * H);
    let b = vec2f(f32(i + 1u) * stepx, plotd[off + i + 1u] * H);
    d = min(d, segDist(p, a, b));
  }
  d = d - hw;
  let la = clamp(0.5 - d, 0.0, 1.0) * c.a;
  o = vec4f(c.rgb * la, la) + o * (1.0 - la);
  return o + glowAdd(c.rgb, d, glow, 0.6 * c.a * (1.0 - la));
}

fn wrapPi(x: f32) -> f32 {
  return x - 6.28318530718 * floor((x + 3.14159265359) / 6.28318530718);
}

fn arcFrag(in: VOut) -> vec4f {
  let glow = f32((in.kind >> 16u) & 255u);
  let round_caps = ((in.kind >> 8u) & 1u) == 1u;
  let p = in.local;
  let ro = in.radius;
  let th = in.prm.z;
  let rc = ro - th * 0.5;
  let a0 = in.prm.x;
  let a1 = in.prm.y;
  let mid = (a0 + a1) * 0.5;
  let ang = mid + wrapPi(atan2(p.x, -p.y) - mid); // 0 = 12 o'clock, clockwise
  let stepa = in.prm.w;
  var d: f32;
  if (stepa > 0.0) { // tick ring: radial ticks of width `extra` px at a0 + k·step within [a0, a1]
    let k = clamp(round((ang - a0) / stepa), 0.0, floor((a1 - a0) / stepa + 1e-3));
    let ka = a0 + k * stepa;
    let dir = vec2f(sin(ka), -cos(ka));
    d = segDist(p, dir * (ro - th), dir * ro) - in.extra * 0.5;
  } else {
    let r = length(p);
    let dr = abs(r - rc) - th * 0.5;
    if (ang >= a0 && ang <= a1) {
      d = dr;
    } else {
      let e = select(a1, a0, abs(wrapPi(ang - a0)) < abs(wrapPi(ang - a1)));
      let dir = vec2f(sin(e), -cos(e));
      if (round_caps) {
        d = length(p - dir * rc) - th * 0.5;
      } else {
        let along = abs(dot(p, vec2f(dir.y * -1.0, dir.x))); // distance to the end ray's line
        d = max(dr, along);
      }
    }
  }
  let a = clamp(0.5 - d, 0.0, 1.0) * in.color.a;
  return vec4f(in.color.rgb * a, a) + glowAdd(in.color.rgb, d, glow, 0.6 * in.color.a * (1.0 - a));
}

// ---- R22 Liquid Glass

const GLUT_N: u32 = 128u;   // entries per row (glass_lut.zig `n`)
const GLUT_STEP: f32 = 0.25; // points per entry
const GLUT_ROWS: u32 = 3u;

fn glutAt(prof: u32, row: u32, depth: f32) -> vec4f {
  let x = clamp(depth / GLUT_STEP - 0.5, 0.0, f32(GLUT_N - 1u));
  let i = u32(floor(x));
  let base = (prof * GLUT_ROWS + row) * GLUT_N;
  return mix(glut[base + i], glut[base + min(i + 1u, GLUT_N - 1u)], x - f32(i));
}
fn glutHdr(prof: u32, k: u32) -> vec4f { return glut[(prof * GLUT_ROWS + 2u) * GLUT_N + k]; }

// The half-resolution backdrop blur, in points (glass_lut.zig backdrop_sigma_pt).
const GLASS_SIGMA_LARGE_PT: f32 = 4.8;

// Full-resolution Gaussian of the sharp backdrop: 3×3 taps with [1 2 1]/4 weights at spacing
// σ·√2 (that kernel's variance is σ²), each tap bilinear. Exact for the clear glass's small frost.
fn sharpGauss(p: vec2f, sigma: f32, sz: vec2f) -> vec3f {
  let h = sigma * 1.41421356;
  var acc = vec3f(0.0);
  for (var j = -1; j <= 1; j++) {
    for (var i = -1; i <= 1; i++) {
      let w = select(0.5, 0.25, i != 0) * select(0.5, 0.25, j != 0);
      let q = clamp(p + vec2f(f32(i), f32(j)) * h, vec2f(0.5), sz - vec2f(0.5)) / sz;
      acc += textureSampleLevel(bdrop, samp, q, 0.0).rgb * w;
    }
  }
  return acc;
}

// The backdrop at frame px `p`, blurred by about σ px: an in-shader Gaussian of the sharp scene up
// to half the large level, then blended (σ² interpolation) into the half-resolution large blur.
// `tail`: share of the wide (large-σ) blur mixed into a narrow core — the measured clear frost is a
// narrow Gaussian with a wide skirt, not one Gaussian (R22 §Frost).
fn backdropAt(p: vec2f, sigma: f32, ppt: f32, tail: f32) -> vec3f {
  let sz = vec2f(textureDimensions(bdrop));
  let uv = clamp(p, vec2f(0.5), sz - vec2f(0.5)) / sz;
  let sl = GLASS_SIGMA_LARGE_PT * ppt;
  let sm = 0.5 * sl;
  if (tail > 0.0) {
    let core = select(sharpGauss(p, sigma, sz), textureSampleLevel(bdrop, samp, uv, 0.0).rgb, sigma < 0.3);
    return mix(core, textureSampleLevel(bdropBlur, samp, uv, 0.0).rgb, tail);
  }
  if (sigma < 0.3) { return textureSampleLevel(bdrop, samp, uv, 0.0).rgb; }
  if (sigma <= sm) { return sharpGauss(p, sigma, sz); }
  let large = textureSampleLevel(bdropBlur, samp, uv, 0.0).rgb;
  return mix(sharpGauss(p, sm, sz), large, clamp((sigma * sigma - sm * sm) / max(sl * sl - sm * sm, 1e-3), 0.0, 1.0));
}

// The glass's measured colour response: a 5×5×5 cube (sRGB-encoded in → out), trilinear.
fn glassCube(prof: u32, c: vec3f) -> vec3f {
  let x = clamp(c, vec3f(0.0), vec3f(1.0)) * 4.0;
  let i = min(vec3u(floor(x)), vec3u(3u));
  let f = x - vec3f(i);
  let base = (prof * GLUT_ROWS + 2u) * GLUT_N + 3u;
  var acc = vec3f(0.0);
  for (var k = 0u; k < 8u; k++) {
    let o = vec3u(k & 1u, (k >> 1u) & 1u, (k >> 2u) & 1u);
    let w = select(1.0 - f.x, f.x, o.x == 1u) * select(1.0 - f.y, f.y, o.y == 1u) * select(1.0 - f.z, f.z, o.z == 1u);
    let j = i + o;
    acc += glut[base + j.x * 25u + j.y * 5u + j.z].rgb * w;
  }
  return acc;
}

fn u_blur_px() -> f32 { return u.plot_xf.w; }

fn roundBoxD(p: vec2f, hs: vec2f, r: f32) -> f32 {
  let q = abs(p) - hs + vec2f(r);
  return length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

// Glass slab: where each pixel samples the backdrop comes from the measured profile (depth inside
// the edge → displacement along the outward normal, per colour channel), plus frost, the glass's
// colour response, the lit rim, a tint, the white-knob morph and a soft shadow outside.
fn glassFrag(in: VOut) -> vec4f {
  let hs = in.prm.xy;
  let ppt = max(in.prm.z, 0.25);
  let morph = clamp(in.prm.w, 0.0, 1.0);
  let prof = u32(in.extra) & 15u;
  let shadow_on = (u32(in.extra) >> 4u) & 1u;
  let p = in.local;
  let r = min(in.radius, min(hs.x, hs.y));
  let q = abs(p) - hs + vec2f(r);
  let qo = max(q, vec2f(0.0));
  let outside = length(qo);
  let d = outside + min(max(q.x, q.y), 0.0) - r;
  var nrm = select(vec2f(0.0, 1.0), vec2f(1.0, 0.0), q.x > q.y);
  if (outside > 0.0) { nrm = qo / outside; }
  nrm *= vec2f(select(-1.0, 1.0, p.x >= 0.0), select(-1.0, 1.0, p.y >= 0.0));
  let hdr = glutHdr(prof, 0u);
  // profiles measured on large shapes are in absolute points (ref 0); small-control profiles scale
  var k = 1.0;
  if (hdr.x > 0.0) { k = clamp(min(hs.x, hs.y) / ppt / hdr.x, 0.2, 4.0); }
  let cov = clamp(0.5 - d, 0.0, 1.0);
  var shade = vec4f(0.0);
  if (shadow_on == 1u && hdr.y > 0.0) {
    let ds = roundBoxD(p - vec2f(0.0, hdr.w * ppt), hs, r);
    let a = hdr.y * exp(-max(ds, 0.0) / max(hdr.z * ppt, 1.0)) * (1.0 - cov);
    shade = vec4f(0.0, 0.0, 0.0, a);
  }
  if (cov <= 0.0) { return shade; }
  let depth = max(-d, 0.0) / ppt / k;
  let r0 = glutAt(prof, 0u, depth);
  let r1 = glutAt(prof, 1u, depth);
  let blur_px = glutHdr(prof, 1u).x * ppt;
  let fp = in.pos.xy;
  let s = ppt * k;
  let sig = r0.w * ppt;
  let tail = glutHdr(prof, 1u).y;
  var col: vec3f;
  // D109 switch knobs (kind bits 8-15 lit rim, 16-23 edge fringe, /255): the switches' glass is
  // small and sits on flat colour, so the measured model alone reads as a flat blob there
  let rimb = f32((in.kind >> 8u) & 255u) / 255.0;
  let fringe = f32((in.kind >> 16u) & 255u) / 255.0 * 2.5 * exp(-depth / 2.5);
  if (r0.x == r0.y && r0.y == r0.z && fringe <= 0.0) {
    col = backdropAt(fp + nrm * r0.y * s, sig, ppt, tail); // no dispersion: one lookup
  } else {
    col = vec3f(backdropAt(fp + nrm * (r0.x - fringe) * s, sig, ppt, tail).r,
                backdropAt(fp + nrm * r0.y * s, sig, ppt, tail).g,
                backdropAt(fp + nrm * (r0.z + fringe) * s, sig, ppt, tail).b);
  }
  _ = blur_px;
  col = glassCube(prof, col);
  col = mix(col, r1.xyz, r1.w);
  col = mix(col, in.color.rgb, in.color.a);
  if (rimb > 0.0) {
    // lit from above: a bright rim strongest on the upper edge, a shade along the lower one
    let up = clamp(-nrm.y, 0.0, 1.0);
    let down = clamp(nrm.y, 0.0, 1.0);
    let dpt = max(-d, 0.0) / ppt;
    col = mix(col, vec3f(1.0), rimb * (0.45 + 0.55 * up) * exp(-dpt / 0.8));
    col = col * (1.0 - rimb * 0.45 * down * exp(-dpt / 2.5));
  }
  // the knob it morphs from: white, letting bits 8-15 /255 of the backdrop through (the
  // dark-appearance "off" knob is ~87 % white), leaning to the tint by bits 16-23 /255
  let kbits = u32(in.extra);
  var knob = vec3f(1.0);
  let kseen = f32((kbits >> 8u) & 255u) / 255.0;
  if (kseen > 0.0 && morph < 1.0) { knob = mix(knob, backdropAt(fp, 0.0, ppt, 0.0), kseen); }
  knob = mix(knob, in.color.rgb, f32((kbits >> 16u) & 255u) / 255.0);
  col = mix(knob, col, morph);
  let c = clamp(col, vec3f(0.0), vec3f(1.0));
  return vec4f(c * cov, cov) + shade * (1.0 - cov);
}

@fragment fn fs(in: VOut) -> @location(0) vec4f {
  let px = in.pos.xy;
  if (px.x < in.clip.x || px.y < in.clip.y || px.x >= in.clip.z || px.y >= in.clip.w) { discard; }
  let kd = in.kind & 255u;
  if (kd == 9u) { return shapeFrag(in); }
  if (kd == 10u) { return plotFrag(in); }
  if (kd == 11u) { return arcFrag(in); }
  if (kd == 12u) { if (((in.kind >> 8u) & 3u) == 3u) { return sphereFrag(in); } return orbFrag(in); }
  if (kd == 14u) {
    if ((in.kind & 0x1000000u) != 0u) { return paneFrag(in); } // R28b prototype panes (aero_pane.wgsl)
    return glassFrag(in);
  }
  if (kd == 13u) { return isoFrag(in); }
  if (in.kind == 6u) { // right-pointing triangle filling the rect (play icon)
    let q = in.local / (in.halfsz * 2.0) + vec2f(0.5); // 0..1
    let edge = 0.5 - abs(q.y - 0.5);                   // half-height at this x
    let d = (edge - q.x * 0.5) * in.halfsz.y * 2.0;    // px inside the slanted edge
    let a = clamp(d + 0.5, 0.0, 1.0) * in.color.a;
    return vec4f(in.color.rgb * a, a);
  }
  if (in.kind == 7u) { // EQ v2: anti-aliased line segment, prm = (x0, y0, x1, y1) px, radius = half width
    let a0 = in.prm.xy;
    let ab = in.prm.zw - a0;
    let t = clamp(dot(px - a0, ab) / max(dot(ab, ab), 1e-6), 0.0, 1.0);
    let d = length(px - (a0 + ab * t)) - in.radius;
    let a = clamp(0.5 - d, 0.0, 1.0) * in.color.a;
    return vec4f(in.color.rgb * a, a);
  }
  if (in.kind == 8u) { // EQ v2: rect whose alpha fades from the top (1) to the bottom (`extra`)
    let q = in.local.y / (in.halfsz.y * 2.0) + 0.5;
    let a = in.color.a * mix(1.0, in.extra, clamp(q, 0.0, 1.0));
    return vec4f(in.color.rgb * a, a);
  }
  if (kd >= 2u) { return audioBody(in); }
  if (kd == 0u && (in.kind & 0x10000u) != 0u) { return aeroBubbleRect(in); }
  var a: f32;
  if (in.kind == 1u) {
    a = textureSampleLevel(atlas, samp, in.uv, 0.0).r;
  } else {
    let r = min(in.radius, min(in.halfsz.x, in.halfsz.y));
    let q = abs(in.local) - in.halfsz + vec2f(r);
    let d = length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0) - r;
    a = clamp(0.5 - d, 0.0, 1.0);
  }
  let alpha = in.color.a * a;
  return vec4f(in.color.rgb * alpha, alpha); // premultiplied
}
