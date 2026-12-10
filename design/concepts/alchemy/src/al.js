// Alchemy table boards (D99) — procedural, original drawing only (no images, no game art; D6).
const AL = (() => {
  function rng(seed) { let a = seed >>> 0; return () => { a |= 0; a = a + 0x6D2B79F5 | 0; let t = Math.imul(a ^ a >>> 15, 1 | a); t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t; return ((t ^ t >>> 14) >>> 0) / 4294967296; }; }
  function setup(cv) { const w = cv.width, h = cv.height, d = 2; cv.style.width = w + 'px'; cv.style.height = h + 'px'; cv.width = w * d; cv.height = h * d; const c = cv.getContext('2d'); c.scale(d, d); c.w = w; c.h = h; return c; }
  function rgba(hex, a) { const n = parseInt(hex.slice(1, 7), 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; }
  function mix(h1, h2, t) { const a = parseInt(h1.slice(1), 16), b = parseInt(h2.slice(1), 16); const f = s => Math.round((a >> s & 255) * (1 - t) + (b >> s & 255) * t); return '#' + ((1 << 24) | (f(16) << 16) | (f(8) << 8) | f(0)).toString(16).slice(1); }
  function glow(c, x, y, r, col, a = 0.6) { const g = c.createRadialGradient(x, y, 0, x, y, r); g.addColorStop(0, rgba(col, a)); g.addColorStop(0.35, rgba(col, a * 0.35)); g.addColorStop(1, rgba(col, 0)); c.save(); c.globalCompositeOperation = 'lighter'; c.fillStyle = g; c.fillRect(x - r, y - r, 2 * r, 2 * r); c.restore(); }
  function txt(c, t, x, y, col, size = 11, align = 'left', font = 'Menlo') { c.font = `${size}px ${font}`; c.fillStyle = col; c.textAlign = align; c.fillText(t, x, y); c.textAlign = 'left'; }
  // original geometric sigil: rings, a star polygon, spokes and notch marks from a seed
  function sigil(c, x, y, r, seed, col, lw = 1.2) {
    const R = rng(seed); c.save(); c.strokeStyle = col; c.lineWidth = lw; c.translate(x, y);
    c.beginPath(); c.arc(0, 0, r, 0, 7); c.stroke();
    if (R() > 0.3) { c.beginPath(); c.arc(0, 0, r * 0.78, 0, 7); c.stroke(); }
    const n = 3 + Math.floor(R() * 5), k = 1 + Math.floor(R() * (n - 1) / 2), rot = R() * 6.28;
    c.beginPath(); for (let i = 0; i <= n; i++) { const a = rot + i * k * 2 * Math.PI / n; const px = Math.cos(a) * r * 0.72, py = Math.sin(a) * r * 0.72; i ? c.lineTo(px, py) : c.moveTo(px, py); } c.stroke();
    const sp = 2 + Math.floor(R() * 4); for (let i = 0; i < sp; i++) { const a = R() * 6.28; c.beginPath(); c.moveTo(Math.cos(a) * r * 0.2, Math.sin(a) * r * 0.2); c.lineTo(Math.cos(a) * r * 1.15, Math.sin(a) * r * 1.15); c.stroke(); c.beginPath(); c.arc(Math.cos(a) * r * 1.15, Math.sin(a) * r * 1.15, lw * 1.6, 0, 7); c.fill && (c.fillStyle = col, c.fill()); }
    for (let i = 0; i < 12; i++) { const a = i * Math.PI / 6; if (R() < 0.5) continue; c.beginPath(); c.moveTo(Math.cos(a) * r, Math.sin(a) * r); c.lineTo(Math.cos(a) * r * 0.9, Math.sin(a) * r * 0.9); c.stroke(); }
    c.beginPath(); c.arc(0, 0, r * 0.12, 0, 7); c.fillStyle = col; c.fill(); c.restore();
  }
  // the brewing map: origin at the centre, essences (targets), hazards, the path of three ingredients
  const ESS = [['PAD', -0.62, -0.38], ['PLUCK', 0.55, -0.5], ['BASS', -0.5, 0.52], ['LEAD', 0.68, 0.18], ['TEXTURE', 0.05, -0.78], ['DRUM', 0.2, 0.72], ['VOX', -0.85, 0.05]];
  function brewMap(c, x, y, w, h, S) {
    c.save(); c.beginPath(); if (S.round) c.ellipse(x + w / 2, y + h / 2, w / 2, h / 2, 0, 0, 7); else c.roundRect(x, y, w, h, S.radius ?? 10); c.clip();
    c.fillStyle = S.bg; c.fillRect(x, y, w, h);
    if (S.bg2) { const g = c.createRadialGradient(x + w / 2, y + h / 2, 0, x + w / 2, y + h / 2, Math.max(w, h) * 0.6); g.addColorStop(0, S.bg2); g.addColorStop(1, rgba(S.bg2.length === 7 ? S.bg2 : '#000000', 0)); c.fillStyle = g; c.fillRect(x, y, w, h); }
    const cx = x + w / 2, cy = y + h / 2, sx = w * 0.46, sy = h * 0.46;
    // contours / grid
    c.strokeStyle = S.grid; c.lineWidth = 1;
    if (S.contours) for (let k = 1; k < 9; k++) { c.beginPath(); for (let a = 0; a <= 6.3; a += 0.05) { const rr = k * 0.11 * (1 + 0.06 * Math.sin(a * 5 + k)); const px = cx + Math.cos(a) * rr * sx, py = cy + Math.sin(a) * rr * sy; a ? c.lineTo(px, py) : c.moveTo(px, py); } c.stroke(); }
    else { for (let gx = x; gx < x + w; gx += 24) { c.beginPath(); c.moveTo(gx + 0.5, y); c.lineTo(gx + 0.5, y + h); c.stroke(); } for (let gy = y; gy < y + h; gy += 24) { c.beginPath(); c.moveTo(x, gy + 0.5); c.lineTo(x + w, gy + 0.5); c.stroke(); } }
    // hazards (clip / mud / phase)
    (S.hazards ?? [[0.15, 0.15, 'CLIP'], [-0.25, -0.05, 'MUD']]).forEach(([hx, hy, t], i) => { const px = cx + hx * sx, py = cy + hy * sy; c.fillStyle = rgba(S.hazard, 0.18); c.beginPath(); for (let a = 0; a <= 6.3; a += 0.3) { const rr = 26 + 8 * Math.sin(a * 3 + i); a ? c.lineTo(px + Math.cos(a) * rr, py + Math.sin(a) * rr) : c.moveTo(px + Math.cos(a) * rr, py + Math.sin(a) * rr); } c.fill(); c.strokeStyle = rgba(S.hazard, 0.7); c.setLineDash([3, 3]); c.stroke(); c.setLineDash([]); txt(c, t, px, py + 4, S.hazard, 10, 'center'); });
    // essences
    ESS.forEach(([t, ex, ey], i) => { const px = cx + ex * sx, py = cy + ey * sy; if (S.glow) glow(c, px, py, 34, S.ess[i % S.ess.length], 0.45); for (let k = 3; k >= 1; k--) { c.strokeStyle = rgba(S.ess[i % S.ess.length], 0.2 + 0.2 * (3 - k)); c.beginPath(); c.arc(px, py, 8 + k * 7, 0, 7); c.stroke(); } sigil(c, px, py, 11, 40 + i * 7, S.ess[i % S.ess.length], 1); txt(c, t, px, py + 38, S.label, 10, 'center'); });
    // path: three ingredient vectors (curved segments), then a salt rotation
    const segs = S.path ?? [[0.42, -0.06, '#3ff0ff'], [-0.18, -0.3, '#ff2a7a'], [-0.5, -0.06, '#7dff6a']];
    let px = cx, py = cy, done = 0; const prog = S.progress ?? 0.62, total = segs.length;
    segs.forEach(([dx, dy, col], i) => { const qx = px + dx * sx, qy = py + dy * sy, mx = (px + qx) / 2 + dy * sy * 0.35, my = (py + qy) / 2 - dx * sx * 0.35;
      c.strokeStyle = rgba(col, 0.95); c.lineWidth = 3; c.setLineDash(i / total < prog ? [] : [5, 5]); c.beginPath(); c.moveTo(px, py); c.quadraticCurveTo(mx, my, qx, qy); c.stroke(); c.setLineDash([]);
      if (S.glow) { c.save(); c.globalCompositeOperation = 'lighter'; c.strokeStyle = rgba(col, 0.25); c.lineWidth = 9; c.beginPath(); c.moveTo(px, py); c.quadraticCurveTo(mx, my, qx, qy); c.stroke(); c.restore(); }
      px = qx; py = qy; done++; });
    // origin + vessel marker at `progress`
    c.fillStyle = S.label; c.beginPath(); c.arc(cx, cy, 4, 0, 7); c.fill();
    const bx = cx + (S.vessel?.[0] ?? 0.2) * sx, by = cy + (S.vessel?.[1] ?? -0.3) * sy;
    if (S.glow) glow(c, bx, by, 30, S.vesselCol, 0.8);
    c.fillStyle = S.vesselCol; c.beginPath(); c.moveTo(bx, by - 11); c.bezierCurveTo(bx + 7, by - 5, bx + 8, by + 2, bx + 6, by + 8); c.lineTo(bx - 6, by + 8); c.bezierCurveTo(bx - 8, by + 2, bx - 7, by - 5, bx, by - 11); c.fill();
    c.strokeStyle = S.label; c.lineWidth = 1; c.beginPath(); c.arc(bx, by, 16, 0, 7); c.stroke();
    if (S.readout) txt(c, S.readout, x + 12, y + h - 12, S.label, 10);
    c.restore();
    if (S.frame) { c.strokeStyle = S.frame; c.lineWidth = 2; c.beginPath(); if (S.round) c.ellipse(x + w / 2, y + h / 2, w / 2, h / 2, 0, 0, 7); else c.roundRect(x, y, w, h, S.radius ?? 10); c.stroke(); }
  }
  function cauldron(c, x, y, r, S) {
    if (S.glow) glow(c, x, y - r * 0.2, r * 2.2, S.liquid, 0.5);
    let g = c.createLinearGradient(x - r, 0, x + r, 0); g.addColorStop(0, S.metal[0]); g.addColorStop(0.45, S.metal[1]); g.addColorStop(1, S.metal[2]);
    c.fillStyle = g; c.beginPath(); c.ellipse(x, y, r, r * 0.32, 0, Math.PI, 0, true); c.bezierCurveTo(x + r, y + r * 0.9, x - r, y + r * 0.9, x - r, y); c.fill();
    c.fillStyle = S.metal[1]; c.beginPath(); c.ellipse(x, y, r * 1.05, r * 0.34, 0, 0, 7); c.fill();
    g = c.createRadialGradient(x, y, 0, x, y, r); g.addColorStop(0, mix(S.liquid, '#ffffff', 0.5)); g.addColorStop(0.6, S.liquid); g.addColorStop(1, mix(S.liquid, '#000000', 0.5));
    c.fillStyle = g; c.beginPath(); c.ellipse(x, y, r * 0.92, r * 0.28, 0, 0, 7); c.fill();
    c.strokeStyle = rgba('#ffffff', 0.5); c.lineWidth = 1; for (let k = 1; k <= 3; k++) { c.beginPath(); c.ellipse(x + 4 * k, y, r * 0.2 * k, r * 0.06 * k, 0, 0, 7); c.stroke(); }
    if (S.runes) for (let i = 0; i < 9; i++) { const a = Math.PI * (0.1 + i * 0.1); const px = x - Math.cos(a) * r * 0.95, py = y + Math.sin(a) * r * 0.55; sigil(c, px, py, 5, 90 + i, S.runes, 0.8); }
  }
  function vial(c, x, y, h, col, S = {}) {
    const w = h * 0.38; c.fillStyle = rgba('#ffffff', 0.08); c.strokeStyle = rgba('#ffffff', 0.45); c.lineWidth = 1;
    c.beginPath(); c.moveTo(x - w * 0.22, y - h); c.lineTo(x - w * 0.22, y - h * 0.55); c.quadraticCurveTo(x - w * 0.6, y - h * 0.4, x - w * 0.6, y - h * 0.2); c.quadraticCurveTo(x - w * 0.6, y, x, y); c.quadraticCurveTo(x + w * 0.6, y, x + w * 0.6, y - h * 0.2); c.quadraticCurveTo(x + w * 0.6, y - h * 0.4, x + w * 0.22, y - h * 0.55); c.lineTo(x + w * 0.22, y - h); c.closePath(); c.fill(); c.stroke();
    c.save(); c.clip(); const lv = y - h * (0.18 + (S.level ?? 0.3)); const g = c.createLinearGradient(0, lv, 0, y); g.addColorStop(0, mix(col, '#ffffff', 0.4)); g.addColorStop(1, col); c.fillStyle = g; c.fillRect(x - w, lv, 2 * w, h); c.restore();
    if (S.glow) glow(c, x, y - h * 0.2, h * 0.7, col, 0.35);
    c.fillStyle = S.cork ?? '#8a5a3a'; c.fillRect(x - w * 0.26, y - h - 5, w * 0.52, 6);
  }
  function crystal(c, x, y, s, col) { c.fillStyle = rgba(col, 0.85); c.strokeStyle = mix(col, '#ffffff', 0.5); c.lineWidth = 1; c.beginPath(); c.moveTo(x, y - s); c.lineTo(x + s * 0.45, y - s * 0.3); c.lineTo(x + s * 0.3, y); c.lineTo(x - s * 0.3, y); c.lineTo(x - s * 0.45, y - s * 0.3); c.closePath(); c.fill(); c.stroke(); c.beginPath(); c.moveTo(x, y - s); c.lineTo(x, y); c.stroke(); }
  function bumper(c, x, y, r, col) { glow(c, x, y, r * 2.4, col, 0.5); let g = c.createRadialGradient(x - r * 0.3, y - r * 0.4, 1, x, y, r); g.addColorStop(0, '#ffffff'); g.addColorStop(0.4, col); g.addColorStop(1, mix(col, '#000000', 0.5)); c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill(); c.strokeStyle = '#e8edf3'; c.lineWidth = 3; c.beginPath(); c.arc(x, y, r + 3, 0, 7); c.stroke(); c.fillStyle = '#fff4e0'; c.beginPath(); c.arc(x, y, r * 0.45, 0, 7); c.fill(); }
  function insert(c, x, y, w, h, col, on) { c.fillStyle = on ? col : rgba(col, 0.25); c.beginPath(); c.moveTo(x, y - h / 2); c.lineTo(x + w / 2, y + h / 2); c.lineTo(x - w / 2, y + h / 2); c.closePath(); c.fill(); if (on) glow(c, x, y, w * 1.8, col, 0.5); }
  function flipper(c, x, y, len, ang, col) { c.save(); c.translate(x, y); c.rotate(ang); c.fillStyle = '#f4f4f0'; c.beginPath(); c.arc(0, 0, 11, Math.PI / 2, Math.PI * 1.5); c.lineTo(len, -4); c.arc(len, 0, 4, -Math.PI / 2, Math.PI / 2); c.lineTo(0, 11); c.fill(); c.strokeStyle = col; c.lineWidth = 3; c.stroke(); c.restore(); }
  function dmd(c, x, y, w, h, text, col) { c.fillStyle = '#0a0503'; c.fillRect(x, y, w, h); const p = 4; for (let yy = y + 2; yy < y + h - 1; yy += p) for (let xx = x + 2; xx < x + w - 1; xx += p) { c.fillStyle = rgba(col, 0.08); c.fillRect(xx, yy, 2.4, 2.4); } c.font = `bold ${h * 0.5}px Menlo`; c.fillStyle = col; c.textAlign = 'center'; c.fillText(text, x + w / 2, y + h * 0.66); c.textAlign = 'left'; glow(c, x + w / 2, y + h / 2, w * 0.4, col, 0.15); }
  function candle(c, x, y, h, col) { c.fillStyle = '#e9e0cf'; c.fillRect(x - 4, y - h, 8, h); glow(c, x, y - h - 6, 26, col, 0.9); c.fillStyle = mix(col, '#ffffff', 0.5); c.beginPath(); c.ellipse(x, y - h - 6, 3, 7, 0, 0, 7); c.fill(); }
  function arch(c, x, y, w, h, col, lw = 2) { c.strokeStyle = col; c.lineWidth = lw; c.beginPath(); c.moveTo(x, y + h); c.lineTo(x, y + h * 0.42); c.quadraticCurveTo(x, y + h * 0.05, x + w / 2, y); c.quadraticCurveTo(x + w, y + h * 0.05, x + w, y + h * 0.42); c.lineTo(x + w, y + h); c.stroke(); }
  function circuit(c, x, y, w, h, col, seed, n = 40) { const R = rng(seed); c.strokeStyle = col; c.lineWidth = 1; for (let i = 0; i < n; i++) { let px = x + R() * w, py = y + R() * h; c.beginPath(); c.moveTo(px, py); for (let k = 0; k < 3; k++) { if (R() < 0.5) px += (R() - 0.5) * 120; else py += (R() - 0.5) * 80; px = Math.max(x, Math.min(x + w, px)); py = Math.max(y, Math.min(y + h, py)); c.lineTo(px, py); } c.stroke(); c.fillStyle = col; c.beginPath(); c.arc(px, py, 2, 0, 7); c.fill(); } }
  function table(c, x0, x1, y0, y1, inset, fill, edge) { c.fillStyle = fill; c.beginPath(); c.moveTo(x0 + inset, y0); c.lineTo(x1 - inset, y0); c.lineTo(x1, y1); c.lineTo(x0, y1); c.closePath(); c.fill(); c.strokeStyle = edge; c.lineWidth = 2; c.stroke(); }
  return { rng, setup, rgba, mix, glow, txt, sigil, brewMap, cauldron, vial, crystal, bumper, insert, flipper, dmd, candle, arch, circuit, table, ESS };
})();
