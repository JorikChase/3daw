// D187 floating glass (docs/research/R28b-liquid-aero.md; src/ui/float_glass.zig). Appended to
// ui.wgsl at build time; reuses its bindings (7 sharp backdrop, 8 half-res backdrop blurred σ 4.8 pt)
// and backdropAt / roundBoxD. Kind 14 (glass) with bit 24 set (draw.pane_flag).
// Panes: uv = (half w px, half h px, px per pt, unused), radius = corner px, color = tint (straight
// RGBA, alpha = strength), extra = variant (bits 0-3) + edge style (bits 4-5):
//   variant 1 clear  — D187's body: almost no frost, edge lens + RGB dispersion, light dimming
//   (R28b study variants, kept for comparison: 0 frost, 2 sky, 3 brutal, 4 opaque)
//   edge 0 = the variant's own, 1 = Brutal (hard 1 pt border, hard offset shadow),
//   2 = Aero sky (sky tint, soft lit rim, gloss, soft shadow)
// Text backings (draw.zig textBacking): variant 5 dark / 6 light; uv = (core half w, half h, px per
// pt, feather px): the backdrop, softly blurred in-shader and veiled to ≥ 4.5:1 against the text
// colour (in `color`), feathered.
// Everything is in sRGB-encoded values like the rest of ui.wgsl.

struct PaneV {
  sigma_pt: f32,    // backdrop blur
  bezel_pt: f32,    // lens zone inside the edge (capped at 20 % of the short side)
  lens_pt: f32,     // max displacement at the edge (outward sampling), as a share of the bezel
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
    case 1u: { return PaneV(0.0, 16.0, 0.8, 0.32, 0.9, 1.15, 0.30, 0.0, 0.10, 0.0); } // no frost: 1 tap (3 in the bezel)
    case 2u: { return PaneV(10.0, 12.0, 0.5, 0.10, 0.8, 1.30, 0.0, 0.42, 0.30, 0.012); }
    case 3u: { return PaneV(6.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.16, 0.0, 0.45, 0.035); }
    case 4u: { return PaneV(0.0, 0.0, 0.0, 0.0, 0.7, 1.0, 0.0, 0.0, 1.0, 0.0); }
    default: { return PaneV(14.0, 10.0, 0.5, 0.12, 1.0, 1.18, 0.16, 0.0, 0.22, 0.015); }
  }
}

fn paneHash(p: vec2f) -> f32 { // interleaved gradient noise (Jimenez 2014)
  return fract(52.9829189 * fract(dot(p, vec2f(0.06711056, 0.00583715))));
}

fn paneLum(c: vec3f) -> f32 { // relative luminance (WCAG) of an sRGB-encoded colour, γ 2 (no pow:
  // over-estimates mid tones slightly vs γ 2.2, so the dark veil errs on the safe side)
  let l = max(c, vec3f(0.0));
  return dot(l * l, vec3f(0.2126, 0.7152, 0.0722));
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

// Veil `col` toward the text's opposite until WCAG 4.5:1 holds (light text: Y ≤ max_y; dark: Y ≥ min_y).
fn paneVeil(col: vec3f, max_y: f32, min_y: f32, floor: f32) -> vec3f {
  let y = paneLum(col);
  var veil = floor;
  var vc = vec3f(0.06, 0.075, 0.09);
  if (max_y > 0.0 && y > max_y) { veil = max(veil, (y - max_y) / max(y - paneLum(vc), 1e-3)); }
  if (min_y > 0.0) {
    vc = vec3f(0.93, 0.975, 1.0);
    if (y < min_y) { veil = max(veil, (min_y - y) / max(paneLum(vc) - y, 1e-3)); }
  }
  return mix(col, vc, clamp(veil, 0.0, 1.0));
}

// D187 soft backing under text: a soft blur of the backdrop, veiled to 4.5:1 (the target comes
// from the text colour in `color`), feathered at the edge.
fn backingFrag(in: VOut, vid: u32) -> vec4f {
  let hs = in.prm.xy;
  let feather = max(in.prm.w, 1.0);
  let d = roundBoxD(in.local, hs, min(in.radius, min(hs.x, hs.y)));
  let a = 1.0 - smoothstep(0.0, feather, d);
  if (a <= 0.0) { return vec4f(0.0); }
  // a small blur of the sharp backdrop in the shader (5 bilinear taps, σ ≈ 3 pt), so a glass run of
  // Clear panes and backings never needs the half-res blur passes
  let sz = vec2f(textureDimensions(bdrop));
  let h = 2.2 * max(in.prm.z, 0.25);
  var col = vec3f(0.0);
  for (var k = 0u; k < 5u; k++) {
    var o = vec2f(0.0);
    if (k > 0u) { o = vec2f(select(-h, h, (k & 1u) == 1u), select(-h, h, k > 2u)); }
    let q = clamp(in.pos.xy + o, vec2f(0.5), sz - vec2f(0.5)) / sz;
    col += textureSampleLevel(bdrop, samp, q, 0.0).rgb * select(0.15, 0.4, k == 0u);
  }
  // the text's own luminance sets the target (4.6:1 for a little margin): light text needs
  // Y_bg ≤ (Y_t + 0.05) / 4.6 − 0.05, dark text Y_bg ≥ 4.6 (Y_t + 0.05) − 0.05
  let yt = paneLum(in.color.rgb);
  if (vid == 5u) { col = paneVeil(col, max((yt + 0.05) / 4.6 - 0.05, 0.005), 0.0, 0.18); }
  else { col = paneVeil(col, 0.0, min(4.6 * (yt + 0.05) - 0.05, 0.95), 0.18); }
  return vec4f(col * a, a);
}

fn paneFrag(in: VOut) -> vec4f {
  let vid = u32(in.extra) & 15u;
  if (vid >= 5u) { return backingFrag(in, vid); }
  let edge = (u32(in.extra) >> 4u) & 3u;
  let hs = in.prm.xy;
  let ppt = max(in.prm.z, 0.25);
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
  let brutal = edge == 1u || (edge == 0u && vid == 3u);
  let sky = edge == 2u || (edge == 0u && vid == 2u);

  // shadow under the pane (soft, lifted); Brutal: a hard offset slab
  var shade = 0.0;
  if (brutal) {
    let ds = roundBoxD(p - vec2f(6.0, 6.0) * ppt, hs, r);
    shade = 0.45 * clamp(0.5 - ds, 0.0, 1.0);
  } else {
    let ds = roundBoxD(p - vec2f(0.0, 10.0 * ppt), hs, r);
    shade = 0.42 * exp(-max(ds, 0.0) / (12.0 * ppt)) + 0.2 * exp(-max(d, 0.0) / (2.0 * ppt));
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
    // lens: a rounded bezel bends the backdrop; displacement grows like a circular profile's slope.
    // Small panes (menus, tooltips) get a narrower bezel: at most 20 % of the short side.
    let bezel = min(V.bezel_pt, 0.2 * min(hs.x, hs.y) / ppt);
    var disp = 0.0;
    if (bezel > 0.0) {
      let t = clamp(1.0 - din / bezel, 0.0, 1.0);
      disp = V.lens_pt * bezel * (1.0 - sqrt(max(1.0 - t * t, 0.0))) * ppt;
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
    if (sky) { tint = mix(in.color.rgb, vec3f(0.62, 0.93, 0.96), up); }
    col = mix(col, tint, in.color.a);
    col = paneVeil(col, V.veil_max_y, V.veil_min_y, V.veil_floor);
  }
  // sky: modern gloss — a soft highlight over the top 40 %, a faint glow pooled at the bottom
  if (sky) {
    col = mix(col, vec3f(1.0), smoothstep(0.42, 0.0, up) * 0.12);
    col += vec3f(0.10, 0.22, 0.25) * smoothstep(0.7, 1.0, up) * 0.35;
  }
  if (V.grain > 0.0) { col += (paneHash(fp * 1.7 + 13.0) - 0.5) * V.grain; }
  // rims: Brutal = a hard 1 pt line; otherwise a specular line lit from the top left, a dimmer
  // one where light leaves (bottom right) and a soft inner glow — a thick, rounded slab
  if (brutal) {
    col = mix(col, vec3f(1.0), 0.55 * step(din, 1.0));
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
