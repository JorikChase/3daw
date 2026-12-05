// One pipeline, one instanced draw for the whole UI: rounded rects (SDF) and glyphs from an R8 atlas.
// Every instance carries its own clip rect, so nested scroll regions need no scissor batching.
struct Uniforms { viewport: vec2f, pad: vec2f };
@group(0) @binding(0) var<uniform> u: Uniforms;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;

struct VIn {
  @builtin(vertex_index) vi: u32,
  @location(0) rect: vec4f,   // x, y, w, h in physical px, top-left origin
  @location(1) uv: vec4f,     // u0, v0, u1, v1 (glyphs)
  @location(2) clip: vec4f,   // x0, y0, x1, y1 in px
  @location(3) color: vec4f,  // unorm8x4, straight alpha
  @location(4) kind: u32,     // 0 = rounded rect, 1 = glyph
  @location(5) radius: f32,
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
  return o;
}

@fragment fn fs(in: VOut) -> @location(0) vec4f {
  let px = in.pos.xy;
  if (px.x < in.clip.x || px.y < in.clip.y || px.x >= in.clip.z || px.y >= in.clip.w) { discard; }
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
