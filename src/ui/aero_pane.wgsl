// R28b floating "liquid Aero" glass panes (docs/research/R28b-liquid-aero.md). PROTOTYPE, only drawn
// when TDAW_AERO_GLASS is set (src/ui/aero_float.zig). Appended to ui.wgsl at build time; reuses its
// bindings (7 sharp backdrop, 8 half-res backdrop blurred σ 4.8 pt) and backdropAt / roundBoxD.
// Kind 14 (glass) with bit 24 set; uv = (half w px, half h px, px per pt, unused),
// radius = corner px, color = tint (straight RGBA, alpha = strength), extra = variant:
//   0 frost  — wide frost (σ 14 pt), adaptive dark veil, strong lit rim, mild lens
//   1 clear  — almost no frost, strong edge lens + RGB dispersion, light dimming layer
//   2 sky    — Aero sky tint (light glass, dark text), soft gloss band, bottom glow
//   3 brutal — flat frost, no lens, hard 1 pt border, hard offset shadow, grain
//   4 opaque — Reduce Transparency fallback: solid surface, rim and shadow kept
// Everything is in sRGB-encoded values like the rest of ui.wgsl.

struct PaneV {
  sigma_pt: f32,    // backdrop blur
  bezel_pt: f32,    // lens zone inside the edge
  lens_pt: f32,     // max displacement at the edge (outward sampling)
  disperse: f32,    // ± fraction of the displacement per R / B channel
  rim: f32,         // lit rim strength
  sat: f32,         // saturation boost of what shows through
  veil_max_y: f32,  // light text: veil until the backdrop's luminance ≤ this (0 = off)
  veil_min_y: f32,  // dark text: veil until the backdrop's luminance ≥ this (0 = off)
  veil_floor: f32,  // veil always at least this much
  grain: f32,
};

fn paneVariant(v: u32) -> PaneV {
  switch v {
    case 1u: { return PaneV(1.2, 22.0, 16.0, 0.32, 0.9, 1.15, 0.30, 0.0, 0.10, 0.0); }
    case 2u: { return PaneV(10.0, 12.0, 6.0, 0.10, 0.8, 1.30, 0.0, 0.42, 0.30, 0.012); }
    case 3u: { return PaneV(6.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.16, 0.0, 0.45, 0.035); }
    case 4u: { return PaneV(0.0, 0.0, 0.0, 0.0, 0.7, 1.0, 0.0, 0.0, 1.0, 0.0); }
    default: { return PaneV(14.0, 10.0, 5.0, 0.12, 1.0, 1.35, 0.16, 0.0, 0.22, 0.015); }
  }
}

fn paneHash(p: vec2f) -> f32 { // interleaved gradient noise (Jimenez 2014)
  return fract(52.9829189 * fract(dot(p, vec2f(0.06711056, 0.00583715))));
}

fn paneLum(c: vec3f) -> f32 { // relative luminance (WCAG) of an sRGB-encoded colour, ≈ γ 2.2
  let l = pow(max(c, vec3f(0.0)), vec3f(2.2));
  return dot(l, vec3f(0.2126, 0.7152, 0.0722));
}

// Wide frost: the half-res blur (σ_b = 4.8 pt) widened by a rotated golden-angle spiral of taps, so
// σ² = σ_b² + σ_s². The per-pixel rotation turns tap ghosting into fine grain (reads as frost).
fn paneFrost(p: vec2f, sigma_pt: f32, ppt: f32) -> vec3f {
  let sb = GLASS_SIGMA_LARGE_PT;
  if (sigma_pt <= sb) { return backdropAt(p, sigma_pt * ppt, ppt, 0.0); }
  let sz = vec2f(textureDimensions(bdrop));
  let ss = sqrt(sigma_pt * sigma_pt - sb * sb) * ppt;
  let rot = paneHash(p) * 6.2831853;
  var acc = vec3f(0.0);
  var wsum = 0.0;
  let n = 28u;
  for (var i = 0u; i < n; i++) {
    let fi = f32(i) + 0.5;
    let r = sqrt(fi / f32(n)) * 2.2 * ss;
    let a = fi * 2.3999632 + rot;
    let o = vec2f(cos(a), sin(a)) * r;
    let w = exp(-0.5 * dot(o, o) / (ss * ss));
    let q = clamp(p + o, vec2f(0.5), sz - vec2f(0.5)) / sz;
    acc += textureSampleLevel(bdropBlur, samp, q, 0.0).rgb * w;
    wsum += w;
  }
  return acc / wsum;
}

fn paneFrag(in: VOut) -> vec4f {
  let hs = in.prm.xy;
  let ppt = max(in.prm.z, 0.25);
  let vid = u32(in.extra) & 15u;
  let V = paneVariant(vid);
  let p = in.local;
  let r = min(in.radius, min(hs.x, hs.y));
  let q = abs(p) - hs + vec2f(r);
  let qo = max(q, vec2f(0.0));
  let outside = length(qo);
  let d = outside + min(max(q.x, q.y), 0.0) - r;
  var nrm = select(vec2f(0.0, 1.0), vec2f(1.0, 0.0), q.x > q.y);
  if (outside > 0.0) { nrm = qo / outside; }
  nrm *= vec2f(select(-1.0, 1.0, p.x >= 0.0), select(-1.0, 1.0, p.y >= 0.0));
  let cov = clamp(0.5 - d, 0.0, 1.0);

  // shadow under the pane (soft, lifted); brutal: hard offset slab
  var shade = 0.0;
  if (vid == 3u) {
    let ds = roundBoxD(p - vec2f(8.0, 8.0) * ppt, hs, r);
    shade = 0.55 * clamp(0.5 - ds, 0.0, 1.0);
  } else {
    let ds = roundBoxD(p - vec2f(0.0, 10.0 * ppt), hs, r);
    shade = 0.34 * exp(-max(ds, 0.0) / (13.0 * ppt)) + 0.18 * exp(-max(d, 0.0) / (2.5 * ppt));
  }
  let shadow = vec4f(0.0, 0.0, 0.0, shade * (1.0 - cov));
  if (cov <= 0.0) { return shadow; }

  let din = max(-d, 0.0) / ppt; // points inside the edge
  let fp = in.pos.xy;
  let up = p.y / max(hs.y, 1.0) * 0.5 + 0.5; // 0 top … 1 bottom
  var col: vec3f;
  if (vid == 4u) {
    col = in.color.rgb;
  } else {
    // lens: a rounded bezel bends the backdrop; displacement grows like a circular profile's slope
    var disp = 0.0;
    if (V.bezel_pt > 0.0) {
      let t = clamp(1.0 - din / V.bezel_pt, 0.0, 1.0);
      disp = V.lens_pt * (1.0 - sqrt(max(1.0 - t * t, 0.0))) * ppt;
    }
    if (V.disperse > 0.0 && disp > 0.05) {
      col = vec3f(paneFrost(fp + nrm * disp * (1.0 - V.disperse), V.sigma_pt, ppt).r,
                  paneFrost(fp + nrm * disp, V.sigma_pt, ppt).g,
                  paneFrost(fp + nrm * disp * (1.0 + V.disperse), V.sigma_pt, ppt).b);
    } else {
      col = paneFrost(fp + nrm * disp, V.sigma_pt, ppt);
    }
    let l0 = dot(col, vec3f(0.2126, 0.7152, 0.0722));
    col = clamp(mix(vec3f(l0), col, V.sat), vec3f(0.0), vec3f(1.0));
    // tint (sky: a vertical gradient from the tint to aqua, Aero's sky)
    var tint = in.color.rgb;
    if (vid == 2u) { tint = mix(in.color.rgb, vec3f(0.62, 0.93, 0.96), up); }
    col = mix(col, tint, in.color.a);
    // contrast control: veil toward the text's opposite until WCAG 4.5:1 holds against the
    // text colour, using the pane's own (blurred) backdrop as the measure
    let y = paneLum(col);
    var veil = V.veil_floor;
    var vc = vec3f(0.06, 0.075, 0.09);
    if (V.veil_max_y > 0.0 && y > V.veil_max_y) {
      veil = max(veil, (y - V.veil_max_y) / max(y - paneLum(vc), 1e-3));
    }
    if (V.veil_min_y > 0.0) {
      vc = vec3f(0.93, 0.975, 1.0);
      if (y < V.veil_min_y) { veil = max(veil, (V.veil_min_y - y) / max(paneLum(vc) - y, 1e-3)); }
    }
    col = mix(col, vc, clamp(veil, 0.0, 1.0));
  }
  // sky: modern gloss — a soft highlight over the top 40 %, a faint glow pooled at the bottom
  if (vid == 2u) {
    let g = smoothstep(0.42, 0.0, up) * 0.16;
    col = mix(col, vec3f(1.0), g);
    col += vec3f(0.10, 0.22, 0.25) * smoothstep(0.7, 1.0, up) * 0.5;
  }
  if (V.grain > 0.0) { col += (paneHash(fp * 1.7 + 13.0) - 0.5) * V.grain; }
  // rims: a specular line lit from the top left, a dimmer one where light leaves (bottom right),
  // plus a wide soft inner glow — the edge reads as a thick, rounded slab
  if (vid == 3u) {
    col = mix(col, vec3f(1.0), 0.6 * step(din, 1.0));
  } else if (V.rim > 0.0) {
    let L = normalize(vec2f(-0.55, -0.83));
    let lit = pow(max(dot(nrm, L), 0.0), 1.5);
    let back = pow(max(dot(nrm, -L), 0.0), 2.0) * 0.45;
    let line = exp(-din / 0.7);
    let glow = exp(-din / 6.0) * 0.12;
    col = mix(col, vec3f(1.0), clamp(V.rim * (line * (0.18 + 0.75 * lit + back) + glow * (0.4 + lit)), 0.0, 0.95));
  }
  let c = clamp(col, vec3f(0.0), vec3f(1.0));
  return vec4f(c * cov, cov) + shadow * (1.0 - cov);
}
