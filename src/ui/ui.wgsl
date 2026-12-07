// 3DAW UI shader (R4, D49). One pipeline, one instanced draw for the whole UI: rounded rects (SDF), glyphs from an R8 atlas,
// and audio clip bodies (D49 view modes) drawn per pixel from precomputed per-slice analysis.
// Every instance carries its own clip rect, so nested scroll regions need no scissor batching.
struct Uniforms { viewport: vec2f, ramp_rows: vec2f, plot_xf: vec4f }; // plot_xf: surface px → main px (x, y offset, 1/scale) // ramp_rows: LUT row for rainbow, spectrogram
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

struct VIn {
  @builtin(vertex_index) vi: u32,
  @location(0) rect: vec4f,   // x, y, w, h in physical px, top-left origin
  @location(1) uv: vec4f,     // glyphs: u0 v0 u1 v1 · audio: slice0, slice1, level base, level length
  @location(2) clip: vec4f,   // x0, y0, x1, y1 in px
  @location(3) color: vec4f,  // unorm8x4, straight alpha
  @location(4) kind: u32,     // low 8 bits: 0 rect, 1 glyph, 2..5 audio body (clip colour, rainbow, 3-band, spectrogram), 6 triangle, 7 segment, 8 vertical fade,
                              // 9 shape (rect SDF v2), 10 plot, 11 arc; high bits: per-kind flags (src/ui/prim.zig)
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
  var acc = vec4f(0.0);

  if (mode == 3u) { // spectrogram: log-frequency heat map, low at the bottom
    let bin = min(63u, u32(clamp(0.5 - in.local.y / w.y, 0.0, 0.9999) * 64.0));
    let word = spec[idx * 16u + bin / 4u];
    let m = (word >> ((bin % 4u) * 8u)) & 255u;
    let mf = f32(m) / 255.0;
    let a = smoothstep(0.12, 0.55, mf) * wa;
    return vec4f(rampAt(m, u.ramp_rows.y) * a, a);
  }

  let w0 = summ[idx * 2u];
  let peak = f32(w0 & 255u) / 255.0 * hh;
  let rms = f32((w0 >> 8u) & 255u) / 255.0 * hh;
  if (mode == 2u) { // 3-band: low / mid / high stacked layers (DJ-style), colours from the ramp
    let w1 = summ[idx * 2u + 1u];
    let lo = f32(w1 & 255u) / 255.0 * hh;
    let mi = f32((w1 >> 8u) & 255u) / 255.0 * hh;
    let hi = f32((w1 >> 16u) & 255u) / 255.0 * hh;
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
  }
  let alpha = in.color.a * a;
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

@fragment fn fs(in: VOut) -> @location(0) vec4f {
  let px = in.pos.xy;
  if (px.x < in.clip.x || px.y < in.clip.y || px.x >= in.clip.z || px.y >= in.clip.w) { discard; }
  let kd = in.kind & 255u;
  if (kd == 9u) { return shapeFrag(in); }
  if (kd == 10u) { return plotFrag(in); }
  if (kd == 11u) { return arcFrag(in); }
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
