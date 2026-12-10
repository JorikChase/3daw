// D101 style tests: painterly, hand-drawn realism — procedural (no images; D6).
// Technique: flat base → many translucent jittered strokes inside a clip → ink outline drawn 2–3
// times with jitter → highlights → paper/canvas grain. Plus small simulations (CA, slide, liquid).
const PT = (() => {
  const RAMP = ['#ff3b3b', '#ff8a2a', '#ffd23a', '#5fe06a', '#3cc8ff', '#8a7bff', '#e07bff']; // D28 spectrum ramp (3die rainbow)
  function rampAt(t) { t = Math.max(0, Math.min(0.9999, t)) * (RAMP.length - 1); const i = Math.floor(t); return AL.mix(RAMP[i], RAMP[i + 1], t - i); }
  function rainbowLinear(c, x0, y0, x1, y1, a = 1) { const g = c.createLinearGradient(x0, y0, x1, y1); RAMP.forEach((col, i) => g.addColorStop(i / (RAMP.length - 1), AL.rgba(col, a))); return g; }
  function rainbowConic(c, x, y, rot = 0, a = 1) { const g = c.createConicGradient(rot, x, y); RAMP.concat([RAMP[0]]).forEach((col, i) => g.addColorStop(i / RAMP.length, AL.rgba(col, a))); return g; }
  // painterly fill of the current clip: base + dabs
  function dabs(c, x, y, w, h, cols, n, seed, size = 10, alpha = 0.18, dir = 0.3) {
    const R = AL.rng(seed); c.save(); c.lineCap = 'round';
    for (let i = 0; i < n; i++) { const px = x + R() * w, py = y + R() * h, l = size * (0.5 + R()), a = dir + (R() - 0.5) * 0.9;
      c.strokeStyle = AL.rgba(cols[Math.floor(R() * cols.length)], alpha * (0.5 + R())); c.lineWidth = size * 0.35 * (0.5 + R());
      c.beginPath(); c.moveTo(px - Math.cos(a) * l / 2, py - Math.sin(a) * l / 2); c.quadraticCurveTo(px + (R() - 0.5) * 4, py + (R() - 0.5) * 4, px + Math.cos(a) * l / 2, py + Math.sin(a) * l / 2); c.stroke(); }
    c.restore();
  }
  // hand-drawn ink: draw path fn twice, jittered
  function ink(c, pathFn, col = '#1a1410', w = 1.6, seed = 1) {
    const R = AL.rng(seed); c.save(); c.strokeStyle = col; c.lineJoin = 'round'; c.lineCap = 'round';
    for (let k = 0; k < 2; k++) { c.lineWidth = w * (k ? 0.55 : 1); c.globalAlpha = k ? 0.5 : 0.85; c.save(); c.translate((R() - 0.5) * 1.2, (R() - 0.5) * 1.2); c.beginPath(); pathFn(c); c.stroke(); c.restore(); }
    c.restore();
  }
  function grain(c, x, y, w, h, seed, a = 0.06) { const R = AL.rng(seed); for (let i = 0; i < w * h / 60; i++) { c.fillStyle = R() < 0.5 ? `rgba(255,255,255,${a * R()})` : `rgba(0,0,0,${a * R()})`; c.fillRect(x + R() * w, y + R() * h, 1.3, 1.3); } }

  // ---------- realistic glass vial (inverted, in a collar) with a CA domain inside
  function vialPath(c, x, y, w, h) { // round top, flat bottom into the collar
    c.moveTo(x - w / 2, y + h); c.lineTo(x - w / 2, y + w / 2); c.arc(x, y + w / 2, w / 2, Math.PI, 0); c.lineTo(x + w / 2, y + h);
  }
  // Cellular automaton: "strain growth" — cells spread upward from seeds like a slow flame;
  // age → colour through the rainbow ramp; old cells become embers then die.
  function caRun(cols, rows, steps, seed, opt = {}) {
    const R = AL.rng(seed), g = new Uint8Array(cols * rows), maxAge = opt.maxAge ?? 26;
    for (let i = 0; i < (opt.seeds ?? 5); i++) g[(rows - 1) * cols + Math.floor(R() * cols)] = 1;
    for (let s = 0; s < steps; s++) {
      const n = g.slice();
      for (let y = 0; y < rows; y++) for (let x = 0; x < cols; x++) { const v = g[y * cols + x]; if (!v) continue;
        n[y * cols + x] = v + 1 > maxAge ? 0 : v + 1;
        if (v < maxAge * 0.5) { // young cells spread: up likely, sideways less, down rarely (flame)
          const tries = [[0, -1, opt.up ?? 0.55], [-1, -1, 0.25], [1, -1, 0.25], [-1, 0, 0.12], [1, 0, 0.12], [0, 1, 0.03]];
          for (const [dx, dy, p] of tries) { const xx = x + dx, yy = y + dy; if (xx < 0 || yy < 0 || xx >= cols || yy >= rows) continue; if (!g[yy * cols + xx] && !n[yy * cols + xx] && R() < p * (opt.energy ?? 0.9)) n[yy * cols + xx] = 1; } } }
      if (opt.reseed && s % 6 === 0) n[(rows - 1) * cols + Math.floor(R() * cols)] = 1;
      g.set(n);
    }
    return { g, cols, rows, maxAge };
  }
  function caDraw(c, ca, x, y, w, h, alpha = 1) {
    const cw = w / ca.cols, ch = h / ca.rows;
    for (let yy = 0; yy < ca.rows; yy++) for (let xx = 0; xx < ca.cols; xx++) { const v = ca.g[yy * ca.cols + xx]; if (!v) continue; const t = v / ca.maxAge;
      const col = t > 0.75 ? AL.mix('#ff8a2a', '#2a120a', (t - 0.75) * 4) : rampAt(0.9 - t * 1.1);
      c.fillStyle = AL.rgba(col, alpha * (t > 0.75 ? 0.6 : 0.95)); c.fillRect(x + xx * cw, y + yy * ch, cw + 0.4, ch + 0.4); }
  }
  function vial(c, x, y, w, h, opt = {}) {
    // collar (machined bronze, painted)
    const cy = y + h;
    c.save(); c.beginPath(); c.ellipse(x, cy + 14, w * 0.75, 12, 0, 0, 7); c.rect(x - w * 0.75, cy - 6, w * 1.5, 20); c.clip();
    c.fillStyle = '#6a4a2a'; c.fillRect(x - w, cy - 10, w * 2, 40); dabs(c, x - w, cy - 10, w * 2, 40, ['#b98a4a', '#3a2412', '#e0b070'], 140, 3, 8, 0.25, 0); c.restore();
    ink(c, cc => { cc.ellipse(x, cy + 14, w * 0.75, 12, 0, 0, Math.PI); cc.moveTo(x - w * 0.75, cy - 6); cc.lineTo(x + w * 0.75, cy - 6); }, '#1a1006', 1.4, 7);
    // liquid + CA domain behind the glass
    c.save(); c.beginPath(); vialPath(c, x, y, w - 6, h - 2); c.closePath(); c.clip();
    let g = c.createLinearGradient(x - w / 2, 0, x + w / 2, 0); g.addColorStop(0, '#0d1418'); g.addColorStop(0.5, '#1a262c'); g.addColorStop(1, '#0a0f12'); c.fillStyle = g; c.fillRect(x - w, y, w * 2, h);
    if (opt.ca) caDraw(c, opt.ca, x - w / 2 + 3, y + 4, w - 6, h - 6);
    if (opt.liquid) { const ly = y + h * (1 - opt.liquid); g = c.createLinearGradient(0, ly, 0, y + h); g.addColorStop(0, AL.rgba(opt.liquidCol, 0.55)); g.addColorStop(1, AL.rgba(opt.liquidCol, 0.85)); c.fillStyle = g; c.fillRect(x - w, ly, w * 2, h); c.strokeStyle = 'rgba(255,255,255,.6)'; c.beginPath(); c.ellipse(x, ly, w / 2 - 3, 3, 0, 0, 7); c.stroke(); }
    c.restore();
    // glass body: thickness, refraction edges, dispersion fringe (rainbow, thin), highlights
    c.save(); c.beginPath(); vialPath(c, x, y, w, h); c.closePath(); c.clip();
    g = c.createLinearGradient(x - w / 2, 0, x + w / 2, 0); g.addColorStop(0, 'rgba(210,235,240,.45)'); g.addColorStop(0.12, 'rgba(210,235,240,.08)'); g.addColorStop(0.85, 'rgba(210,235,240,.04)'); g.addColorStop(1, 'rgba(210,235,240,.35)'); c.fillStyle = g; c.fillRect(x - w, y, w * 2, h);
    c.globalCompositeOperation = 'lighter'; c.globalAlpha = 0.35; c.fillStyle = rainbowLinear(c, 0, y, 0, y + h, 1); c.fillRect(x + w / 2 - 4, y, 3, h); c.globalAlpha = 1; c.globalCompositeOperation = 'source-over';
    c.fillStyle = 'rgba(255,255,255,.75)'; c.beginPath(); c.roundRect(x - w * 0.32, y + w * 0.35, w * 0.09, h * 0.7, 4); c.fill();
    c.fillStyle = 'rgba(255,255,255,.35)'; c.beginPath(); c.roundRect(x + w * 0.18, y + w * 0.5, w * 0.05, h * 0.5, 3); c.fill();
    c.restore();
    ink(c, cc => vialPath(cc, x, y, w, h), '#0d1418', 1.6, 11);
  }

  // ---------- waterslide: a painted copper trough on struts along a spline, water + essences
  function spline(pts, n = 200) { const out = []; for (let i = 0; i < pts.length - 1; i++) { const p0 = pts[Math.max(0, i - 1)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[Math.min(pts.length - 1, i + 2)];
      for (let k = 0; k < n / (pts.length - 1); k++) { const t = k / (n / (pts.length - 1)), t2 = t * t, t3 = t2 * t; const f = (a, b, cc, d) => 0.5 * (2 * b + (-a + cc) * t + (2 * a - 5 * b + 4 * cc - d) * t2 + (-a + 3 * b - 3 * cc + d) * t3); out.push([f(p0[0], p1[0], p2[0], p3[0]), f(p0[1], p1[1], p2[1], p3[1]), f(p0[2], p1[2], p2[2], p3[2])]); } }
    out.push(pts[pts.length - 1]); return out; }
  function slide(c, path, opt = {}) { // path: [x, y, z] screen points (z = height for struts)
    const W = opt.width ?? 18, sx = p => p[0], sy = p => p[1] - p[2];
    // struts
    for (let i = 0; i < path.length; i += 14) { const p = path[i]; c.strokeStyle = '#4a2e18'; c.lineWidth = 4; c.beginPath(); c.moveTo(sx(p), sy(p) + 6); c.lineTo(sx(p), p[1] + 40); c.stroke(); c.strokeStyle = 'rgba(224,176,112,.5)'; c.lineWidth = 1.5; c.beginPath(); c.moveTo(sx(p) - 1.5, sy(p) + 6); c.lineTo(sx(p) - 1.5, p[1] + 40); c.stroke(); }
    // trough (outer copper), water (inner), rim highlight
    const stroke = (wd, col) => { c.strokeStyle = col; c.lineWidth = wd; c.lineCap = 'round'; c.lineJoin = 'round'; c.beginPath(); path.forEach((p, i) => i ? c.lineTo(sx(p), sy(p)) : c.moveTo(sx(p), sy(p))); c.stroke(); };
    stroke(W + 8, '#2a1608'); stroke(W + 4, '#9a5a2a'); stroke(W - 2, '#d9884a');
    stroke(W - 6, 'rgba(40,120,150,.95)');
    // flow streaks (scroll with phase) and rainbow caustics
    c.save(); c.setLineDash([10, 16]); c.lineDashOffset = -(opt.phase ?? 0) * 26; stroke(2, 'rgba(220,250,255,.7)'); c.lineDashOffset = -(opt.phase ?? 0) * 26 + 13; c.globalAlpha = 0.5; c.setLineDash([4, 30]);
    c.strokeStyle = rainbowLinear(c, sx(path[0]), 0, sx(path[path.length - 1]), 0, 0.9); c.lineWidth = 3; c.beginPath(); path.forEach((p, i) => i ? c.lineTo(sx(p), sy(p) + 2) : c.moveTo(sx(p), sy(p) + 2)); c.stroke(); c.restore();
    // rivets
    for (let i = 4; i < path.length; i += 9) { const p = path[i]; c.fillStyle = '#f0c080'; c.beginPath(); c.arc(sx(p), sy(p) - W / 2 - 1, 1.6, 0, 7); c.fill(); }
    grain(c, Math.min(...path.map(sx)) - 20, Math.min(...path.map(sy)) - 20, Math.max(...path.map(sx)) - Math.min(...path.map(sx)) + 40, 200, 4, 0.05);
  }
  // essence: a glass ball with a rainbow core (its sound's spectrum), painted
  function essence(c, x, y, r, hueT = 0.5, spin = 0) {
    c.fillStyle = 'rgba(0,0,0,.35)'; c.beginPath(); c.ellipse(x + 2, y + r * 0.9, r * 0.9, r * 0.3, 0, 0, 7); c.fill();
    c.save(); c.beginPath(); c.arc(x, y, r, 0, 7); c.clip();
    c.fillStyle = rainbowConic(c, x, y, spin, 0.9); c.fillRect(x - r, y - r, 2 * r, 2 * r);
    const g = c.createRadialGradient(x, y, 0, x, y, r); g.addColorStop(0, AL.rgba(rampAt(hueT), 0.9)); g.addColorStop(0.45, AL.rgba(rampAt(hueT), 0.35)); g.addColorStop(1, 'rgba(10,20,25,.55)'); c.fillStyle = g; c.fillRect(x - r, y - r, 2 * r, 2 * r);
    c.restore();
    c.fillStyle = 'rgba(255,255,255,.85)'; c.beginPath(); c.ellipse(x - r * 0.35, y - r * 0.4, r * 0.28, r * 0.16, -0.6, 0, 7); c.fill();
    ink(c, cc => cc.arc(x, y, r, 0, 7), '#0d1418', 1.3, Math.floor(x));
  }
  function slideRun(path, n, steps, dt = 1 / 30) { // 1-D physics along the path: v += g·slope − drag; spacing ≥ 22 samples
    const balls = []; for (let i = 0; i < n; i++) balls.push({ s: -i * 30, v: 0 });
    for (let k = 0; k < steps; k++) for (let i = 0; i < balls.length; i++) { const b = balls[i]; const j = Math.max(0, Math.min(path.length - 2, Math.floor(b.s)));
      const dz = path[j][2] - path[j + 1][2]; b.v += (dz * 9 + 0.6) * dt * 8 - b.v * 0.6 * dt; b.v = Math.max(0.2, b.v); b.s += b.v * dt * 10;
      if (i > 0 && b.s > balls[i - 1].s - 22) b.s = balls[i - 1].s - 22; b.s = Math.min(b.s, path.length - 1); }
    return balls;
  }

  // ---------- 2-D particle liquid (position-based, simple): N particles in a circle under gravity
  function liquidRun(n, steps, seed, R = 1) {
    const Rn = AL.rng(seed), P = []; for (let i = 0; i < n; i++) P.push({ x: (Rn() - 0.5) * 0.8, y: Rn() * 0.5 - 0.6, vx: 0, vy: 0 });
    const h = 0.11;
    for (let s = 0; s < steps; s++) {
      for (const p of P) { p.vy += 0.012; p.px = p.x; p.py = p.y; p.x += p.vx; p.y += p.vy; }
      for (let it = 0; it < 2; it++) for (let i = 0; i < n; i++) for (let j = i + 1; j < n; j++) { const a = P[i], b = P[j]; let dx = b.x - a.x, dy = b.y - a.y; const d = Math.hypot(dx, dy); if (d < h && d > 1e-6) { const m = (h - d) * 0.5 / d; dx *= m; dy *= m; a.x -= dx; a.y -= dy; b.x += dx; b.y += dy; } }
      for (const p of P) { const d = Math.hypot(p.x, p.y); if (d > R - 0.04) { p.x *= (R - 0.04) / d; p.y *= (R - 0.04) / d; } p.vx = (p.x - p.px) * 0.98; p.vy = (p.y - p.py) * 0.98; }
    }
    return P;
  }
  // metaball shading of the particles into an image (fake refraction tint, rainbow by depth)
  function liquidDraw(c, P, cx, cy, r, opt = {}) {
    const S = Math.ceil(r * 2), img = c.createImageData(S * 2, S * 2), d = img.data, sc = 2; // render at 2× like the canvas
    for (let yy = 0; yy < S * 2; yy++) for (let xx = 0; xx < S * 2; xx++) { const ux = (xx / sc - r) / r, uy = (yy / sc - r) / r; if (ux * ux + uy * uy > 1) continue;
      let f = 0; for (const p of P) { const dx = ux - p.x, dy = uy - p.y; f += 0.006 / (dx * dx + dy * dy + 0.002); }
      if (f < 1) continue; const depth = Math.min(1, (uy + 1) / 2); const col = rampAt(opt.hueBase + depth * opt.hueSpan); const n = parseInt(col.slice(1), 16);
      const edge = Math.min(1, (f - 1) * 1.2), lit = 0.55 + 0.45 * (1 - depth); const i = (yy * S * 2 + xx) * 4;
      d[i] = (n >> 16 & 255) * lit + 255 * (1 - edge) * 0.5; d[i + 1] = (n >> 8 & 255) * lit + 255 * (1 - edge) * 0.5; d[i + 2] = (n & 255) * lit + 255 * (1 - edge) * 0.5; d[i + 3] = 235; }
    const tmp = document.createElement('canvas'); tmp.width = S * 2; tmp.height = S * 2; tmp.getContext('2d').putImageData(img, 0, 0);
    c.drawImage(tmp, cx - r, cy - r, 2 * r, 2 * r);
  }
  return { RAMP, rampAt, rainbowLinear, rainbowConic, dabs, ink, grain, vial, vialPath, caRun, caDraw, spline, slide, essence, slideRun, liquidRun, liquidDraw };
})();
