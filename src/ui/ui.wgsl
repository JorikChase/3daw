// 3DAW UI shader (R4, D49). One pipeline, one instanced draw for the whole UI: rounded rects (SDF), glyphs from an R8 atlas,
// and audio clip bodies (D49 view modes) drawn per pixel from precomputed per-slice analysis.
// Every instance carries its own clip rect, so nested scroll regions need no scissor batching.
struct Uniforms { viewport: vec2f, ramp_rows: vec2f }; // ramp_rows: LUT row for rainbow, spectrogram
@group(0) @binding(0) var<uniform> u: Uniforms;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;
// per slice: [peak | rms<<8 | centroid<<16, low | mid<<8 | high<<16]
@group(0) @binding(3) var<storage, read> summ: array<u32>;
// per slice: 64 log-frequency magnitudes (u8), 16 words
@group(0) @binding(4) var<storage, read> spec: array<u32>;
// 256 × rows RGBA8 colour ramps from design/tokens.json waveform presets (log-Hz axis)
@group(0) @binding(5) var ramp: texture_2d<f32>;

struct VIn {
  @builtin(vertex_index) vi: u32,
  @location(0) rect: vec4f,   // x, y, w, h in physical px, top-left origin
  @location(1) uv: vec4f,     // glyphs: u0 v0 u1 v1 · audio: slice0, slice1, level base, level length
  @location(2) clip: vec4f,   // x0, y0, x1, y1 in px
  @location(3) color: vec4f,  // unorm8x4, straight alpha
  @location(4) kind: u32,     // 0 rect, 1 glyph, 2..5 audio body (clip colour, rainbow, 3-band, spectrogram), 6 triangle, 7 segment, 8 vertical fade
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
  let mode = in.kind - 2u;
  let w = in.halfsz * 2.0;
  let fx = clamp(in.local.x / w.x + 0.5, 0.0, 0.99999);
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
  let ap = clamp(peak - ypx + 0.5, 0.0, 1.0);
  let ar = clamp(rms - ypx + 0.5, 0.0, 1.0);
  acc = over(acc, col * 0.78, ap * wa);
  acc = over(acc, min(col * 1.15 + vec3f(0.06), vec3f(1.0)), ar * wa);
  return acc;
}

@fragment fn fs(in: VOut) -> @location(0) vec4f {
  let px = in.pos.xy;
  if (px.x < in.clip.x || px.y < in.clip.y || px.x >= in.clip.z || px.y >= in.clip.w) { discard; }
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
  if (in.kind >= 2u) { return audioBody(in); }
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
