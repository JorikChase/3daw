// 3MAGIC pixel-art style test (D107): a procedural pixel renderer at native resolution.
// Every pixel is a material + a light level; the light level picks a shade from that material's
// ramp, fractional levels are ordered-dithered (Bayer 4×4); fog and depth tint per layer.
// Original art only (D6).
const PX = (() => {
  const RAMPS = {
    void: ['#07070f', '#0b0c18', '#10132a', '#161b36', '#1c2440'],
    stone: ['#121322', '#1d2036', '#2b3049', '#3d455e', '#566276', '#7a8796'],
    moss: ['#0f1a16', '#16291d', '#1f3d24', '#2f5a2e', '#4a7b37', '#79a84a'],
    rust: ['#1c0e0b', '#341912', '#55271a', '#7e3d21', '#a9612e', '#d99047'],
    wood: ['#150e0b', '#2a1b12', '#43291a', '#5f3c22', '#83582f'],
    metal: ['#0f1018', '#1d1f2b', '#323645', '#4e5465', '#788092', '#aeb6c2'],
    water: ['#06121b', '#0b2130', '#123646', '#1b5059', '#2b7472', '#4fa196', '#a6e0cf'],
    glass: ['#1a2a33', '#33505a', '#5d8a92', '#9cc8ca', '#e4f4ee'],
    ember: ['#2a0c06', '#5c1a08', '#a5360c', '#e5661a', '#ffae48', '#ffe9a6'],
    cable: ['#0c0b10', '#1b1820', '#2e2a36', '#4a4458'],
  };
  const RAINBOW = ['#e8463c', '#f28a2e', '#f2cf3f', '#62c96a', '#3fb6e8', '#8270f0', '#d870e8']; // 7-step quantised ramp
  const BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map(v => (v + 0.5) / 16);
  const hex = h => { const n = parseInt(h.slice(1), 16); return [n >> 16 & 255, n >> 8 & 255, n & 255]; };
  const RGB = {}; for (const k in RAMPS) RGB[k] = RAMPS[k].map(hex); const RB = RAINBOW.map(hex);

  function Canvas(w, h) {
    const mat = new Array(w * h).fill(null), lvl = new Float32Array(w * h), emis = new Array(w * h).fill(null), depth = new Float32Array(w * h).fill(-1e9), fog = new Float32Array(w * h);
    return { w, h, mat, lvl, emis, depth, fog,
      // put a material pixel with a base light level, at a depth (higher = nearer)
      put(x, y, m, l, d = 0) { x |= 0; y |= 0; if (x < 0 || y < 0 || x >= w || y >= h) return; const i = y * w + x; if (d < depth[i]) return; depth[i] = d; mat[i] = m; lvl[i] = l; emis[i] = null; },
      // an emissive colour pixel (automaton cells, marble cores): fixed colour, not lit
      glow(x, y, rgb, d = 0) { x |= 0; y |= 0; if (x < 0 || y < 0 || x >= w || y >= h) return; const i = y * w + x; if (d < depth[i]) return; depth[i] = d; emis[i] = rgb; mat[i] = 'E'; },
    };
  }
  // lights: [{x, y, r, rgb, k}] add to levels (and tint) ; ambient from top-left via `l` already
  function shade(cv, lights, opt = {}) {
    const { w, h } = cv, out = new Uint8ClampedArray(w * h * 4);
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) { const i = y * w + x; const m = cv.mat[i]; let r, g, b;
      let tr = 0, tg = 0, tb = 0, add = 0;
      for (const L of lights) { const dx = x - L.x, dy = (y - L.y) * 1.6, d2 = dx * dx + dy * dy; if (d2 > L.r * L.r) continue; const f = (1 - Math.sqrt(d2) / L.r) ** 2 * L.k; add += f; tr += L.rgb[0] * f; tg += L.rgb[1] * f; tb += L.rgb[2] * f; }
      if (m === 'E') { [r, g, b] = cv.emis[i]; }
      else if (m) { const ramp = RGB[m]; let lv = cv.lvl[i] + add * 1.8 - cv.fog[i] * 1.2; lv = Math.max(0, Math.min(ramp.length - 1, lv)); const lo = Math.floor(lv), fr = lv - lo; const pick = fr > BAYER[(y & 3) * 4 + (x & 3)] ? Math.min(ramp.length - 1, lo + 1) : lo; [r, g, b] = ramp[pick];
        const t = Math.min(0.35, add * 0.25); r = r * (1 - t) + (tr / Math.max(add, 1e-3)) * t; g = g * (1 - t) + (tg / Math.max(add, 1e-3)) * t; b = b * (1 - t) + (tb / Math.max(add, 1e-3)) * t; }
      else { const base = RGB.void; const lv = Math.max(0, Math.min(4, 1.2 + (1 - y / h) * 1.6 + add * 0.8)); const lo = Math.floor(lv), fr = lv - lo; [r, g, b] = base[fr > BAYER[(y & 3) * 4 + (x & 3)] ? Math.min(4, lo + 1) : lo]; }
      // fog: blend toward the haze colour (cool, colour-graded), dithered
      const f = cv.fog[i]; if (f > 0) { const hz = opt.haze ?? [40, 60, 92]; const fa = f > BAYER[(y & 3) * 4 + (x & 3)] * 0.9 ? f * 0.55 : f * 0.3; r = r * (1 - fa) + hz[0] * fa; g = g * (1 - fa) + hz[1] * fa; b = b * (1 - fa) + hz[2] * fa; }
      out[i * 4] = r; out[i * 4 + 1] = g; out[i * 4 + 2] = b; out[i * 4 + 3] = 255; }
    return new ImageData(out, w, h);
  }
  function line(cv, x0, y0, x1, y1, f) { x0 |= 0; y0 |= 0; x1 |= 0; y1 |= 0; const dx = Math.abs(x1 - x0), dy = -Math.abs(y1 - y0), sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1; let e = dx + dy; for (;;) { f(x0, y0); if (x0 === x1 && y0 === y1) break; const e2 = 2 * e; if (e2 >= dy) { e += dy; x0 += sx; } if (e2 <= dx) { e += dx; y0 += sy; } } }
  // show an ImageData nearest-neighbour at scale k into a <canvas>
  function blit(canvas, img, k, crop) { const c = canvas.getContext('2d'); const t = document.createElement('canvas'); t.width = img.width; t.height = img.height; t.getContext('2d').putImageData(img, 0, 0);
    c.imageSmoothingEnabled = false; const [sx, sy, sw, sh] = crop || [0, 0, img.width, img.height]; canvas.width = sw * k; canvas.height = sh * k; canvas.style.width = sw * k + 'px'; canvas.style.height = sh * k + 'px'; c.imageSmoothingEnabled = false; c.drawImage(t, sx, sy, sw, sh, 0, 0, sw * k, sh * k); }
  return { RAMPS, RAINBOW, RB, BAYER, hex, Canvas, shade, line, blit };
})();

// ---------- the vignette: island corner with grid, waterway bend + gate, vial + automaton, module + cable, marbles
function magicVignette(W = 480, H = 270, seed = 3, opt = {}) {
  const cv = PX.Canvas(W, H), R = AL.rng(seed);
  const O = opt.origin ?? [W * 0.5, 26]; const iso = (gx, gy) => [O[0] + (gx - gy) * 8, O[1] + (gx + gy) * 4]; // 16×8 iso tiles
  // pilings under the island, in fog (far layer)
  for (let k = 0; k < 9; k++) { const [px, py] = iso(k * 2 + 1, 18); for (let y = py + 8; y < H; y++) for (let x = -1; x <= 1; x++) { cv.put(px + x, y, 'wood', 1.4 - x * 0.4, -50); cv.fog[(y | 0) * W + (px + x | 0)] = Math.min(1, (y - py) / 70); } }
  // island top: 18×18 tiles, mortar lines, moss, cracks; side face 10 px
  for (let gy = 0; gy < 18; gy++) for (let gx = 0; gx < 18; gx++) { const [cx, cy] = iso(gx, gy);
    for (let y = -4; y <= 4; y++) { const half = 8 - Math.abs(y) * 2; for (let x = -half; x < half; x++) { const edge = Math.abs(y) === 4 || x === -half || x === half - 1; const n = R();
      cv.put(cx + x, cy + y, n < 0.04 && !edge ? 'moss' : 'stone', edge ? 1.3 : 2.4 + (n - 0.5) * 0.6 - (gx + gy) * 0.02, 0); } } }
  // side faces (front-left and front-right edges)
  for (let g = 0; g < 18; g++) { const [ax, ay] = iso(g, 17.5), [bx, by] = iso(17.5, g);
    for (let k = 0; k < 10; k++) { for (let x = -8; x < 8; x++) { cv.put(ax + x, ay + 4 + k + (x + 8) * 0.5 - 4, 'stone', 1.6 - k * 0.08, -1); cv.put(bx + x, by + 4 + k - (x + 8) * 0.5 + 4, 'stone', 1.0 - k * 0.08, -1); } } }
  // cracks and rust stains (decay)
  for (let k = 0; k < 18; k++) { let [x, y] = iso(R() * 17, R() * 17); for (let t = 0; t < 8 + R() * 10; t++) { x += R() < 0.5 ? 1 : -1; y += R() < 0.6 ? 0.5 : 0; cv.put(x, y, 'stone', 0.6, 0.5); } }
  for (let k = 0; k < 6; k++) { const [x, y] = iso(R() * 17, R() * 17); for (let dy = 0; dy < 6; dy++) for (let dx = -2; dx <= 2; dx++) if (R() < 0.5) cv.put(x + dx, y + dy * 0.5, 'rust', 1.4, 0.5); }
  // moss creeping and hanging vines from the front edge
  for (let k = 0; k < 26; k++) { const g = R() * 18; const [x, y] = iso(g, 17.6); const len = 4 + R() * 22; for (let t = 0; t < len; t++) cv.put(x + Math.sin(t * 0.4 + k) * 1.2, y + 6 + t, 'moss', 2.6 - t / len * 2, 3); }
  // the waterway: an organic channel around the grid (not square), with one bend and a gate
  const ring = []; for (let a = 0; a < Math.PI * 2; a += 0.004) { const rr = 7.6 + 0.6 * Math.sin(a * 3 + 1) + 0.35 * Math.sin(a * 7); ring.push([9 + Math.cos(a) * rr, 9 + Math.sin(a) * rr, a]); }
  const gateA = 0.65; // gate position on the ring (radians)
  for (const [gx, gy, a] of ring) { const [x, y] = iso(gx, gy); const upstream = (a > gateA && a < gateA + 2.2); // water raised behind the gate
    for (let w = -4; w <= 4; w++) { const lip = Math.abs(w) >= 3; cv.put(x + w, y + (lip ? -1 : 0), lip ? 'stone' : 'water', lip ? 3.4 : (upstream ? 3.6 : 2.6) + (R() < 0.05 ? 2 : 0) + (w === -1 ? 0.8 : 0), 2); } }
  // an output channel leaving the ring to the front-right edge (dragged input → output)
  for (let t = 0; t < 1; t += 0.005) { const gx = 14.5 + t * 4, gy = 12 + t * 7; const [x, y] = iso(gx, gy); for (let w = -3; w <= 3; w++) cv.put(x + w, y, Math.abs(w) >= 3 ? 'stone' : 'water', Math.abs(w) >= 3 ? 3.4 : 2.4 + (R() < 0.06 ? 2.2 : 0), 2); }
  // waterfall spill off the edge
  { const [x, y] = iso(18.4, 19); for (let t = 0; t < 40; t++) for (let w = -2; w <= 2; w++) { cv.put(x + w, y + t, 'water', 3 + (R() < 0.3 ? 2 : 0) - t * 0.03, 4); cv.fog[((y + t) | 0) * W + (x + w | 0)] = t / 60; } }
  // the gate (dam): wooden planks in an iron frame across the channel
  { const a = gateA, rr = 7.6 + 0.6 * Math.sin(a * 3 + 1) + 0.35 * Math.sin(a * 7); const [x, y] = iso(9 + Math.cos(a) * rr, 9 + Math.sin(a) * rr);
    for (let k = 0; k < 12; k++) for (let w = -6; w <= 6; w++) cv.put(x + w, y - k + 2, Math.abs(w) >= 5 ? 'metal' : 'wood', Math.abs(w) >= 5 ? 3.5 - k * 0.1 : 2.4 - (k % 3 === 0 ? 1 : 0), 6);
    for (let w = -7; w <= 7; w++) cv.put(x + w, y - 13, 'metal', 4.4, 6);
    cv.put(x + 7, y - 15, 'rust', 4, 6); cv.put(x + 7, y - 16, 'rust', 4.6, 6); // the wheel
    opt.gate = [x, y]; }
  // module: a heat-sink box placed freely on the grid, fins + ember slit, with a cable
  const [mx, my] = iso(12, 5);
  for (let k = 0; k < 18; k++) for (let x = -12; x <= 12; x++) { const fin = (x + 12) % 4 === 0 && k < 14; cv.put(mx + x, my - k + Math.abs(x) * 0.35, fin ? 'metal' : 'rust', fin ? 4.2 - k * 0.05 : (x < 0 ? 2.4 : 1.6) - k * 0.02, 10); }
  for (let x = -8; x <= 8; x++) for (let k = 3; k < 6; k++) cv.glow(mx + x, my - k, PX.hex(['#a5360c', '#e5661a', '#ffae48'][(k + x) % 3 < 0 ? 0 : (k + x) % 3]), 11);
  // vial on a collar at the grid's left, with a cellular automaton (rainbow, 1 px cells)
  const [vx, vy] = iso(3, 7); const vw = 13, vh = 46;
  const ca = PT.caRun(vw - 4, vh - 6, opt.tick ?? 48, 9, { seeds: 3, reseed: true, maxAge: 22 });
  for (let k = 0; k < 7; k++) for (let x = -10; x <= 10; x++) cv.put(vx + x, vy - k + Math.abs(x) * 0.3, 'rust', 3 - (x > 0 ? 1 : 0) - k * 0.1, 10);
  for (let y = 0; y < vh; y++) for (let x = 0; x < vw; x++) { const px = vx - (vw >> 1) + x, py = vy - 7 - vh + y; const top = y < 6 && Math.hypot(x - vw / 2 + 0.5, (y - 6) * 1.2) > vw / 2; if (top) continue;
    const wall = x === 0 || x === vw - 1 || (y < 7 && Math.hypot(x - vw / 2 + 0.5, (y - 6) * 1.2) > vw / 2 - 1.2);
    if (wall) { cv.put(px, py, 'glass', x === 0 ? 3.4 : 2.2, 12); continue; }
    const cx = x - 2, cy = y - 4; const v = (cx >= 0 && cy >= 0 && cx < ca.cols && cy < ca.rows) ? ca.g[cy * ca.cols + cx] : 0;
    if (v) { const t = v / ca.maxAge; if (t > 0.78) cv.put(px, py, 'ember', 2.5 - (t - 0.78) * 8, 12); else cv.glow(px, py, PX.RB[Math.min(6, Math.floor((1 - t / 0.78) * 7))], 12); }
    else cv.put(px, py, 'glass', x === 2 ? 2.4 : 0.4, 12); }
  for (let y = 10; y < vh - 4; y += 1) cv.put(vx - (vw >> 1) + 2, vy - 7 - vh + y, 'glass', 4, 13); // specular streak
  // cable from the module down across the grid, sagging, to the vial collar (drawn in iso, with a post)
  { const p0 = [mx - 13, my - 3], p1 = [vx + 11, vy - 2]; let prev = null;
    for (let t = 0; t <= 1; t += 0.003) { const x = p0[0] + (p1[0] - p0[0]) * t, y = p0[1] + (p1[1] - p0[1]) * t + Math.sin(t * Math.PI) * 14; cv.put(x, y + 1, 'cable', 0.5, 9); cv.put(x, y, 'metal', 2.2, 9); cv.put(x, y - 1, 'metal', 3.6, 9); }
    for (let k = 0; k < 9; k++) cv.put((p0[0] + p1[0]) / 2, (p0[1] + p1[1]) / 2 + 14 - k, 'metal', 3, 8); }
  // essence marbles riding the water (rainbow core, glass rim, highlight), with tiny wakes
  const marbles = opt.marbles ?? [[1.15, 0], [1.6, 3], [2.05, 5], [4.6, 1]];
  for (const [a, hi] of marbles) { const rr = 7.6 + 0.6 * Math.sin(a * 3 + 1) + 0.35 * Math.sin(a * 7); const [x, y] = iso(9 + Math.cos(a) * rr, 9 + Math.sin(a) * rr);
    for (let dy = -2; dy <= 2; dy++) for (let dx = -2; dx <= 2; dx++) { const d = Math.hypot(dx, dy); if (d > 2.3) continue; if (d > 1.5) cv.put(x + dx, y - 2 + dy, 'glass', 2.6, 14); else cv.glow(x + dx, y - 2 + dy, PX.RB[(hi + (dx > 0 ? 1 : 0)) % 7], 14); }
    cv.glow(x - 1, y - 3, [240, 250, 245], 15); cv.put(x + 3, y, 'water', 6, 3); cv.put(x + 4, y + 1, 'water', 5, 3); }
  // small ferns and dust motes
  for (let k = 0; k < 14; k++) { const [x, y] = iso(R() * 17, R() * 17); for (let t = 0; t < 4; t++) { cv.put(x - t, y - t * 0.6, 'moss', 3.5, 1); cv.put(x + t, y - t * 0.6, 'moss', 3.2, 1); } }
  const lights = [{ x: vx, y: vy - 30, r: 80, rgb: [210, 110, 230], k: 1.5 }, { x: mx, y: my - 4, r: 80, rgb: [255, 140, 60], k: 1.3 }, { x: opt.gate[0], y: opt.gate[1], r: 40, rgb: [120, 220, 210], k: 0.5 }];
  for (let k = 0; k < 40; k++) { const x = R() * W, y = R() * H * 0.8; cv.glow(x, y, [180, 190, 210].map(v => v * (0.3 + R() * 0.3)), -5); }
  // fog bank low in the frame (the depth layer under the island)
  for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) { const i = y * W + x; const f = Math.max(0, (y - H * 0.78) / (H * 0.22)) * 0.8; cv.fog[i] = Math.max(cv.fog[i], f); }
  return PX.shade(cv, lights, { haze: [46, 66, 96] });
}
