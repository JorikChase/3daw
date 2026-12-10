// R22 Liquid Glass backdrop passes (docs/research/R22-liquid-glass.md). When a frame holds glass
// instances, everything drawn before the first one is rendered into a `scene` texture; this file
// blurs it at half resolution (two separable passes) and blits it into the frame, after which the
// glass instances (ui.wgsl, kind 14) sample both. Full-screen triangle, no vertex buffer.
struct BlurU {
  dir: vec2f,      // (1,0) horizontal, (0,1) vertical
  dst_size: vec2f, // destination texels
  spread: f32,     // tap distance in destination texels (σ ≈ 1.41 · spread)
  _p0: f32,
  _p1: f32,
  _p2: f32,
};
@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var smp: sampler;
@group(0) @binding(2) var<uniform> bu: BlurU;

struct V { @builtin(position) pos: vec4f, @location(0) uv: vec2f };

@vertex fn tri(@builtin(vertex_index) i: u32) -> V {
  let p = vec2f(f32((i << 1u) & 2u), f32(i & 2u));
  var o: V;
  o.pos = vec4f(p * 2.0 - 1.0, 0.0, 1.0);
  o.uv = vec2f(p.x, 1.0 - p.y);
  return o;
}

// exact copy of the scene into the frame (premultiplied, replaces the clear)
@fragment fn blit(v: V) -> @location(0) vec4f {
  return textureLoad(src, vec2i(v.pos.xy), 0);
}

// 9-tap binomial Gaussian through 5 bilinear taps; the first pass also halves the resolution
// (bilinear between the 2×2 source texels under each destination texel).
@fragment fn blur(v: V) -> @location(0) vec4f {
  let uv = v.pos.xy / bu.dst_size;
  let t = bu.dir * bu.spread / bu.dst_size;
  var c = textureSampleLevel(src, smp, uv, 0.0) * 0.2270270270;
  c += textureSampleLevel(src, smp, uv + t * 1.3846153846, 0.0) * 0.3162162162;
  c += textureSampleLevel(src, smp, uv - t * 1.3846153846, 0.0) * 0.3162162162;
  c += textureSampleLevel(src, smp, uv + t * 3.2307692308, 0.0) * 0.0702702703;
  c += textureSampleLevel(src, smp, uv - t * 3.2307692308, 0.0) * 0.0702702703;
  return c;
}
