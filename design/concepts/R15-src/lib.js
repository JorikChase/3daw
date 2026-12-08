// R15 concept-board drawing kit (inlined into every board by build.py; boards stay self-contained).
// Everything is deterministic synthetic data (seeded), drawn once: boards are static (D36).
// Colours: Studio Dark tokens from design/tokens.json + R15 *proposed* tokens (marked p.*).
// D58 base (data + neon + brutal, sci-fi panels): near-black wells, hairline frames, hard
// corners, neon only on data and live state. Every value here is a token a D59 theme may change.
const T = {
  bg: '#0b0c0e', inset: '#060708', panel: '#101114', raised: '#16181c', hover: '#1f2228',
  grid: '#15171b', gridBar: '#23262c', divider: '#000000', frame: '#2a2e36', frameHi: '#454b57',
  text: '#eef0ea', text2: '#9599a3', dim: '#5a5f69',
  accent: '#ffb21a', accentSoft: '#2b2108', auto: '#ff3355', mod: '#19e3ff', warn: '#ffe14d', play: '#3dff8a', rec: '#ff2a3d',
  // proposed R15 data tokens (dyn.* / analyzer.*), neon on dark (D58)
  gr: '#ff2e6e',        // p.dyn.gr      gain reduction (downward)
  up: '#00f0c0',        // p.dyn.up      upward gain (expansion / upward comp)
  key: '#c07bff',       // p.dyn.key     sidechain / key signal
  inFill: '#2a2e36',    // p.dyn.in      input level body
  out: '#f4f6f0',       // p.dyn.out     output level line
  pre: '#4a505c',       // p.analyzer.pre
  other: '#5b7cff',     // p.analyzer.other (collision track)
  over: '#ff2a3d',
};
// p.shape.* (D59): what a theme changes beyond colour. The boards draw with the base values.
const SHAPE = { radius: 0, frameW: 1, cornerTick: 6, glow: 7, knob: 'arc' };
const RAMP = [[30, '#ff3b3b'], [120, '#ff8a2a'], [400, '#ffd23a'], [1200, '#5fe06a'], [3500, '#3cc8ff'], [9000, '#8a7bff'], [16000, '#e07bff']];
const HEAT = [[0, '#050607'], [0.25, '#1a1040'], [0.5, '#6a1a7a'], [0.7, '#ff2e6e'], [0.85, '#ffb21a'], [1, '#fffbe0']];

const hex = h => [parseInt(h.slice(1, 3), 16), parseInt(h.slice(3, 5), 16), parseInt(h.slice(5, 7), 16)];
const lerp = (a, b, t) => a + (b - a) * t;
const clamp = (x, a, b) => Math.max(a, Math.min(b, x));
function mix(c1, c2, t) { const a = hex(c1), b = hex(c2); return [lerp(a[0], b[0], t), lerp(a[1], b[1], t), lerp(a[2], b[2], t)]; }
function rgba(c, a = 1) { const v = typeof c === 'string' ? hex(c) : c; return `rgba(${v[0] | 0},${v[1] | 0},${v[2] | 0},${a})`; }
function rampAt(f) {
  if (f <= RAMP[0][0]) return hex(RAMP[0][1]);
  for (let i = 1; i < RAMP.length; i++) if (f <= RAMP[i][0]) {
    const t = Math.log(f / RAMP[i - 1][0]) / Math.log(RAMP[i][0] / RAMP[i - 1][0]);
    return mix(RAMP[i - 1][1], RAMP[i][1], t);
  }
  return hex(RAMP[RAMP.length - 1][1]);
}
function heatAt(u) {
  u = clamp(u, 0, 1);
  for (let i = 1; i < HEAT.length; i++) if (u <= HEAT[i][0]) return mix(HEAT[i - 1][1], HEAT[i][1], (u - HEAT[i - 1][0]) / (HEAT[i][0] - HEAT[i - 1][0]));
  return hex(HEAT[HEAT.length - 1][1]);
}
function rng(seed) { return function () { seed |= 0; seed = seed + 0x6D2B79F5 | 0; let t = Math.imul(seed ^ seed >>> 15, 1 | seed); t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t; return ((t ^ t >>> 14) >>> 0) / 4294967296; }; }

function canvas(id, w, h) {
  const c = document.getElementById(id); const d = window.devicePixelRatio || 1;
  c.width = w * d; c.height = h * d; c.style.width = w + 'px'; c.style.height = h + 'px';
  const g = c.getContext('2d'); g.scale(d, d); g.textBaseline = 'middle'; return g;
}
const FMIN = 20, FMAX = 20000;
const fToU = f => Math.log(f / FMIN) / Math.log(FMAX / FMIN);
const uToF = u => FMIN * Math.pow(FMAX / FMIN, u);

// ---- filter magnitudes (analog prototypes; the real device uses matched digital sections)
function cabs(re, im) { return Math.hypot(re, im); }
function bandDb(b, f) {
  const w = f / b.f, q = b.q || 0.707, A = Math.pow(10, (b.g || 0) / 40);
  switch (b.t) {
    case 'bell': { const n = cabs(1 - w * w, w * A / q), d = cabs(1 - w * w, w / (A * q)); return 20 * Math.log10(n / d); }
    case 'ls': { const s = Math.sqrt(A) / q; const n = cabs(A - A * w * w, s * w) * A, d = cabs(1 - A * w * w, s * w); return 20 * Math.log10(n / d); }
    case 'hs': { const s = Math.sqrt(A) / q; const n = cabs(1 - A * w * w, s * w) * A, d = cabs(A - w * w, s * w); return 20 * Math.log10(n / d); }
    case 'hp': { const n = (b.slope || 24) / 6; return -10 * Math.log10(1 + Math.pow(1 / w, 2 * n)); }
    case 'lp': { const n = (b.slope || 24) / 6; return -10 * Math.log10(1 + Math.pow(w, 2 * n)); }
    case 'notch': { return 20 * Math.log10(cabs(1 - w * w, 0) / cabs(1 - w * w, w / q) + 1e-6); }
    case 'tilt': { return (b.g || 0) * Math.tanh(Math.log2(w) * 0.6) / 2; }
  }
  return 0;
}
function curveDb(bands, f) { let s = 0; for (const b of bands) if (b.on !== false) s += bandDb(b, f); return s; }

// ---- synthetic program spectrum (dB, -100..0) at frequency f; seed picks the "instrument"
function progSpec(f, kind = 'mix', jitter = 0) {
  const lf = Math.log10(f);
  let db = -18 - 4.5 * (lf - 2.0) * 3.32 * 0.9; // ~ -4.5 dB/oct pink-ish above 100 Hz
  if (f < 60) db -= (60 - f) * 0.35;
  const bump = (fc, w, a) => a * Math.exp(-Math.pow(Math.log2(f / fc) / w, 2));
  if (kind === 'mix') db += bump(70, 0.5, 9) + bump(250, 0.9, 3) + bump(3000, 0.8, 4) + bump(9000, 0.6, -3);
  if (kind === 'vocal') db += bump(220, 0.4, 8) + bump(900, 0.5, 6) + bump(2900, 0.5, 8) + bump(7500, 0.4, 5) - (f < 120 ? 25 : 0);
  if (kind === 'bass') db += bump(55, 0.5, 14) + bump(110, 0.4, 8) + bump(220, 0.4, 2) - Math.max(0, (lf - 3.2)) * 30;
  if (kind === 'guitar') db += bump(180, 0.6, 3) + bump(1800, 0.9, 7) - (f < 90 ? 20 : 0);
  // harmonic comb for tonal sources
  if (kind === 'vocal' || kind === 'bass') { const f0 = kind === 'vocal' ? 196 : 55; const h = f / f0; const d = Math.abs(h - Math.round(h)); if (h < 40) db += 7 * Math.exp(-d * d * 60) - 3; }
  return db + jitter;
}
function specArray(n, kind, seed, rough = 2.5) {
  const r = rng(seed); const a = []; let j = 0;
  for (let i = 0; i < n; i++) { j = j * 0.6 + (r() - 0.5) * rough; a.push(progSpec(uToF(i / (n - 1)), kind, j)); }
  return a;
}

// ---- drawing helpers (D58: hard edges; glow only on data)
function glow(g, c, b = SHAPE.glow) { g.shadowColor = rgba(c, 0.85); g.shadowBlur = b; }
function noGlow(g) { g.shadowBlur = 0; g.shadowColor = 'transparent'; }
function rr(g, x, y, w, h, r) { g.beginPath(); g.rect(x, y, w, h); }
function corners(g, x, y, w, h, c = T.frameHi, k = SHAPE.cornerTick) { // sci-fi registration marks
  g.strokeStyle = c; g.lineWidth = 1; g.beginPath();
  for (const [px, py, dx, dy] of [[x, y, 1, 1], [x + w, y, -1, 1], [x, y + h, 1, -1], [x + w, y + h, -1, -1]]) { g.moveTo(px + 0.5 * dx, py + k * dy); g.lineTo(px + 0.5 * dx, py + 0.5 * dy); g.lineTo(px + k * dx, py + 0.5 * dy); }
  g.stroke();
}
function fillRR(g, x, y, w, h, r, c) {
  noGlow(g); g.fillStyle = c; g.fillRect(x, y, w, h);
  if (c === T.inset && w > 60 && h > 40) { g.strokeStyle = T.frame; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, h - 1); corners(g, x, y, w, h); }
  else if (c === T.raised || c === T.hover) { g.strokeStyle = T.frame; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, h - 1); }
}
function text(g, s, x, y, c = T.text2, size = 10, align = 'left', weight = 400, mono = false) {
  noGlow(g); g.fillStyle = c; g.textAlign = align;
  const label = !mono && size <= 9.5; if (label) s = String(s).toUpperCase();
  g.letterSpacing = label ? '0.08em' : '0px';
  g.font = `${label ? Math.max(weight, 600) : weight} ${label ? size - 0.5 : size}px ${mono || label ? "'JetBrains Mono','SF Mono',ui-monospace,monospace" : "Inter,'SF Pro Text',system-ui,sans-serif"}`; g.fillText(s, x, y);
  g.letterSpacing = '0px';
}
function line(g, x1, y1, x2, y2, c, w = 1, dash) { noGlow(g); g.strokeStyle = c; g.lineWidth = w; g.setLineDash(dash || []); g.beginPath(); g.moveTo(x1, y1); g.lineTo(x2, y2); g.stroke(); g.setLineDash([]); }
function freqGrid(g, x, y, w, h, opts = {}) {
  const fs = [20, 30, 40, 50, 60, 70, 80, 90, 100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 20000];
  for (const f of fs) { const X = x + fToU(f) * w; const major = [100, 1000, 10000].includes(f); line(g, X, y, X, y + h, major ? T.gridBar : T.grid, 1); }
  if (opts.labels !== false) for (const [f, l] of [[50, '50'], [100, '100'], [200, '200'], [500, '500'], [1000, '1k'], [2000, '2k'], [5000, '5k'], [10000, '10k']]) text(g, l, x + fToU(f) * w + 3, y + h - 7, T.dim, 9, 'left', 400, true);
}
function dbGrid(g, x, y, w, h, lo, hi, step, labelRight = true) {
  for (let d = Math.ceil(lo / step) * step; d <= hi; d += step) {
    const Y = y + h * (1 - (d - lo) / (hi - lo)); line(g, x, Y, x + w, Y, d === 0 ? T.gridBar : T.grid, 1);
    if (labelRight) text(g, (d > 0 ? '+' : '') + d, x + w - 4, Y - 6, T.dim, 9, 'right', 400, true);
  }
}
// spectrum fill (D28 ramp kept as data colour), hard top edge with a neon rim
function spectrumFill(g, x, y, w, h, arr, lo, hi, alpha = 0.55, solid) {
  noGlow(g); const n = arr.length; const col = (i) => x + i / (n - 1) * w; const Y = v => y + h * (1 - (clamp(v, lo, hi) - lo) / (hi - lo));
  const grad = g.createLinearGradient(x, 0, x + w, 0);
  for (let k = 0; k <= 24; k++) { const u = k / 24; grad.addColorStop(u, rgba(solid ? hex(solid) : rampAt(uToF(u)), alpha)); }
  g.beginPath(); g.moveTo(x, y + h); for (let i = 0; i < n; i++) g.lineTo(col(i), Y(arr[i])); g.lineTo(x + w, y + h); g.closePath();
  g.fillStyle = grad; g.fill();
  const vg = g.createLinearGradient(0, y, 0, y + h); vg.addColorStop(0, 'rgba(6,7,8,0.1)'); vg.addColorStop(1, 'rgba(6,7,8,0.92)');
  g.fillStyle = vg; g.fill();
  const rim = g.createLinearGradient(x, 0, x + w, 0); for (let k = 0; k <= 24; k++) { const u = k / 24; rim.addColorStop(u, rgba(solid ? hex(solid) : rampAt(uToF(u)), 0.95)); }
  g.strokeStyle = rim; g.lineWidth = 1; g.shadowColor = 'rgba(255,255,255,0.25)'; g.shadowBlur = 4;
  g.beginPath(); for (let i = 0; i < n; i++) { const X = col(i), Yv = Y(arr[i]); i ? g.lineTo(X, Yv) : g.moveTo(X, Yv); } g.stroke(); noGlow(g);
}
function spectrumLine(g, x, y, w, h, arr, lo, hi, c, lw = 1, a = 1) {
  const n = arr.length; noGlow(g); if (a > 0.6 && lw >= 1.2) glow(g, c, 5);
  g.strokeStyle = rgba(c, a); g.lineWidth = lw; g.beginPath();
  for (let i = 0; i < n; i++) { const X = x + i / (n - 1) * w, Y = y + h * (1 - (clamp(arr[i], lo, hi) - lo) / (hi - lo)); i ? g.lineTo(X, Y) : g.moveTo(X, Y); }
  g.stroke(); noGlow(g);
}
// knob (A4 kept): bare 270° track + neon value arc + hard tick, no face disc (D58). Theme may swap to wedge/bar.
function knob(g, x, y, r, u, label, value, color = T.accent, bipolar = false) {
  noGlow(g); const a0 = Math.PI * 0.75, a1 = Math.PI * 2.25; const am = bipolar ? Math.PI * 1.5 : a0; const av = a0 + (a1 - a0) * u;
  g.lineCap = 'butt';
  g.strokeStyle = T.gridBar; g.lineWidth = 2; g.beginPath(); g.arc(x, y, r, a0, a1); g.stroke();
  for (let k = 0; k <= 10; k++) { const a = a0 + (a1 - a0) * k / 10; line(g, x + Math.cos(a) * (r + 3), y + Math.sin(a) * (r + 3), x + Math.cos(a) * (r + 5), y + Math.sin(a) * (r + 5), T.frame); }
  glow(g, color, 6); g.strokeStyle = color; g.lineWidth = 3; g.beginPath(); g.arc(x, y, r, Math.min(am, av), Math.max(am, av)); g.stroke(); noGlow(g);
  line(g, x + Math.cos(av) * (r - 8), y + Math.sin(av) * (r - 8), x + Math.cos(av) * (r + 1), y + Math.sin(av) * (r + 1), T.text, 1.5);
  if (label) text(g, label, x, y + r + 10, T.text2, 8.5, 'center');
  if (value) text(g, value, x, y + r + 21, T.text, 9.5, 'center', 500, true);
}
function chip(g, x, y, w, s, on = false, c = T.accent, h = 16) { // outlined when off, solid neon when on
  noGlow(g);
  if (on) { glow(g, c, 6); g.fillStyle = c; g.fillRect(x, y, w, h); noGlow(g); }
  else { g.fillStyle = T.inset; g.fillRect(x, y, w, h); g.strokeStyle = T.frame; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, h - 1); }
  g.fillStyle = on ? '#050607' : T.text2; g.textAlign = 'center'; g.letterSpacing = '0.06em'; g.font = `${on ? 700 : 500} 9px 'JetBrains Mono','SF Mono',ui-monospace,monospace`; g.fillText(String(s).toUpperCase(), x + w / 2, y + h / 2 + 0.5); g.letterSpacing = '0px';
}
function marker(g, x, y, n) { // numbered callout matching the legend (board annotation, not product UI)
  noGlow(g); g.fillStyle = '#ffffff'; g.beginPath(); g.arc(x, y, 8, 0, 7); g.fill(); g.strokeStyle = '#000'; g.lineWidth = 2; g.stroke();
  g.fillStyle = '#111'; g.textAlign = 'center'; g.font = "700 10px Inter,system-ui,sans-serif"; g.fillText(String(n), x, y + 0.5);
}
function panelFrame(g, x, y, w, h, title, sub) { // sci-fi instrument panel: hairline frame, header strip, corner marks
  noGlow(g); g.fillStyle = T.panel; g.fillRect(x, y, w, h); g.strokeStyle = T.frame; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, h - 1);
  g.fillStyle = T.bg; g.fillRect(x + 1, y + 1, w - 2, 21); line(g, x, y + 22, x + w, y + 22, T.frame);
  glow(g, T.play, 6); g.fillStyle = T.play; g.fillRect(x + 8, y + 8, 6, 6); noGlow(g);
  g.fillStyle = T.text; g.textAlign = 'left'; g.letterSpacing = '0.14em'; g.font = "700 10.5px 'JetBrains Mono','SF Mono',ui-monospace,monospace"; g.fillText(String(title).toUpperCase(), x + 22, y + 11.5);
  const tw = g.measureText(String(title).toUpperCase()).width; g.letterSpacing = '0px';
  if (sub) text(g, sub, x + 22 + tw + 14, y + 11.5, T.dim, 10, 'left', 400, true);
  g.fillStyle = T.frame; for (let k = 0; k < 12; k++) g.fillRect(x + w - 16 - k * 5, y + 9, 3, 4); // header serration (themeable)
  corners(g, x, y, w, h, T.frameHi, 9);
}
// ---- dynamics simulation: program envelope → detector → gain computer → ballistics
function gainComputer(x, t, r, w) { const s = r >= 100 ? 0 : 1 / r; const d = x - t; if (2 * d < -w) return 0; if (w > 0 && 2 * Math.abs(d) <= w) return (s - 1) * (d + w / 2) ** 2 / (2 * w); return (t + d * s) - x; }
function programEnv(n, seed, style = 'drums') { // dB per step (1 step = 5 ms)
  const r = rng(seed); const a = [];
  for (let i = 0; i < n; i++) {
    const beat = i % 100, half = i % 200, bar = i % 400; let v = -40 + (r() - 0.5) * 3;
    if (style !== 'vocal') { v = Math.max(v, -4 - beat * 0.55); if (half >= 100) v = Math.max(v, -9 - (half - 100) * 0.9); v = Math.max(v, -22 - (i % 25) * 0.8 + (r() - 0.5) * 2); }
    if (style === 'vocal') { const ph = Math.sin(i / 37) * 6 + Math.sin(i / 11) * 2; v = (bar < 340 ? -16 + ph : -45) + (r() - 0.5) * 2; if (bar === 0 || bar === 170) v += 6; }
    if (style === 'master') { v = Math.max(v, -3 - beat * 0.25 + (r() - 0.5) * 2); v = Math.max(v, -10 + Math.sin(i / 47) * 2 + (r() - 0.5) * 3); }
    a.push(v);
  }
  return a;
}
function compSim(env, p) { // returns {gr[], out[]}
  const ca = Math.exp(-5 / Math.max(p.att, 0.01)), cr = Math.exp(-5 / p.rel); let gs = 0; const gr = [], out = [];
  for (const x of env) { const gc = gainComputer(x, p.t, p.r, p.k); const a = Math.abs(gc) > Math.abs(gs) ? ca : cr; gs = a * gs + (1 - a) * gc; gr.push(gs); out.push(x + gs + (p.mk || 0)); }
  return { gr, out };
}
// ImageData blit that respects the canvas transform (putImageData ignores it on HiDPI).
function blit(g, img, x, y) { const oc = document.createElement('canvas'); oc.width = img.width; oc.height = img.height; oc.getContext('2d').putImageData(img, 0, 0); g.drawImage(oc, x, y); }
