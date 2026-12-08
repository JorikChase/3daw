// Alien Studio boards — shared drawing (D65, D78). Inlined into each board by build.py.
// Everything is drawn here; no images or font files. Deterministic (seeded) so renders are stable.
const AS = (() => {
  const PAL = {
    aero: '#1f93e6', deep: '#0b5aa6', aqua: '#2fe6d6', teal: '#0aa9b8', leaf: '#86e05a', lime: '#c9f75f',
    bio: '#b4ff39', xeno: '#ff4fd8', uv: '#8a6bff', amber: '#ffb23a', coral: '#ff6b7a', ice: '#9ff3ff',
    phos: '#7dffd4', phosDim: '#2e8c77', well: '#03161f', well2: '#062633', wellLine: '#0d4152', ink: '#0b2a40'
  };
  const HUES = ['#2fe6d6', '#86e05a', '#4fb8ff', '#ff4fd8', '#8a6bff', '#ffb23a', '#b4ff39', '#ff6b7a'];
  function rng(seed) { let a = seed >>> 0; return () => { a |= 0; a = a + 0x6D2B79F5 | 0; let t = Math.imul(a ^ a >>> 15, 1 | a); t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t; return ((t ^ t >>> 14) >>> 0) / 4294967296; }; }
  function setup(cv) {
    const w = cv.width, h = cv.height, d = 2;
    cv.style.width = w + 'px'; cv.style.height = h + 'px'; cv.width = w * d; cv.height = h * d;
    const c = cv.getContext('2d'); c.scale(d, d); c.w = w; c.h = h; return c;
  }
  function rgba(hex, a) { const n = parseInt(hex.slice(1), 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; }
  function mix(h1, h2, t) { const a = parseInt(h1.slice(1), 16), b = parseInt(h2.slice(1), 16); const f = s => Math.round((a >> s & 255) * (1 - t) + (b >> s & 255) * t); return '#' + ((1 << 24) | (f(16) << 16) | (f(8) << 8) | f(0)).toString(16).slice(1); }

  // glossy bubble (Frutiger Aero) with optional neon core (alien)
  function bubble(c, x, y, r, hue, o = {}) {
    c.save();
    if (o.glow) { c.shadowColor = rgba(hue, .9); c.shadowBlur = o.glow; }
    let g = c.createRadialGradient(x, y + r * .15, r * .1, x, y, r);
    g.addColorStop(0, rgba(hue, o.core ?? .18)); g.addColorStop(.62, rgba(hue, (o.core ?? .18) + .12));
    g.addColorStop(.86, rgba(hue, .62)); g.addColorStop(.96, 'rgba(255,255,255,.9)'); g.addColorStop(1, rgba(hue, 0));
    c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill(); c.restore();
    // specular
    g = c.createRadialGradient(x - r * .35, y - r * .42, 0, x - r * .35, y - r * .42, r * .5);
    g.addColorStop(0, 'rgba(255,255,255,.95)'); g.addColorStop(.35, 'rgba(255,255,255,.45)'); g.addColorStop(1, 'rgba(255,255,255,0)');
    c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill();
    // bottom caustic
    c.fillStyle = 'rgba(255,255,255,.35)'; c.beginPath(); c.ellipse(x + r * .1, y + r * .68, r * .38, r * .1, 0, 0, 7); c.fill();
    if (o.ring) { c.strokeStyle = o.ring; c.lineWidth = o.ringW || 2; c.beginPath(); c.arc(x, y, r + 4, 0, 7); c.stroke(); }
  }
  function floaters(c, w, h, n, seed, a = .5, maxR = 14) {
    const R = rng(seed);
    for (let i = 0; i < n; i++) { const r = 2 + R() * R() * maxR; c.globalAlpha = a * (.4 + R() * .6); bubble(c, R() * w, R() * h, r, R() < .5 ? '#bff4ff' : '#e8fbff'); }
    c.globalAlpha = 1;
  }
  function caustics(c, w, h, seed, a = .12) {
    const R = rng(seed); c.save(); c.globalCompositeOperation = 'lighter'; c.strokeStyle = `rgba(200,250,255,${a})`;
    for (let i = 0; i < 26; i++) { c.lineWidth = .6 + R() * 1.6; c.beginPath(); let x = R() * w, y = R() * h * .6; c.moveTo(x, y);
      for (let k = 0; k < 4; k++) { x += (R() - .5) * 90; y += (R() - .3) * 40; c.quadraticCurveTo(x + (R() - .5) * 50, y - 20, x, y); } c.stroke(); }
    c.restore();
  }
  // grid & scan in a terminal well
  function wellBg(c, w, h, o = {}) {
    let g = c.createLinearGradient(0, 0, 0, h); g.addColorStop(0, o.top || '#0a3040'); g.addColorStop(1, o.bot || '#020f16');
    c.fillStyle = g; c.fillRect(0, 0, w, h);
    c.strokeStyle = rgba('#7dffd4', o.grid ?? .06); c.lineWidth = 1;
    const s = o.step || 24; for (let x = .5; x < w; x += s) { c.beginPath(); c.moveTo(x, 0); c.lineTo(x, h); c.stroke(); }
    for (let y = .5; y < h; y += s) { c.beginPath(); c.moveTo(0, y); c.lineTo(w, y); c.stroke(); }
    c.fillStyle = 'rgba(125,255,212,.025)'; for (let y = 0; y < h; y += 3) c.fillRect(0, y, w, 1);
  }
  function label(c, t, x, y, col = '#7dffd4', size = 10, align = 'left', font) {
    c.font = `${font || '500'} ${size}px ${font ? 'Avenir Next' : 'Menlo'}`; c.fillStyle = col; c.textAlign = align; c.fillText(t, x, y); c.textAlign = 'left';
  }
  // organic tapered vein (modulation link), with travelling pulses at phase
  function vein(c, x0, y0, x1, y1, col, o = {}) {
    const bend = o.bend ?? .35, mx = (x0 + x1) / 2 + (y1 - y0) * bend, my = (y0 + y1) / 2 - (x1 - x0) * bend;
    const pt = t => [(1 - t) * (1 - t) * x0 + 2 * (1 - t) * t * mx + t * t * x1, (1 - t) * (1 - t) * y0 + 2 * (1 - t) * t * my + t * t * y1];
    c.save(); c.lineCap = 'round'; c.shadowColor = col; c.shadowBlur = o.glow ?? 8;
    const N = 40, w0 = o.w0 ?? 4, w1 = o.w1 ?? 1.2;
    for (let i = 0; i < N; i++) { const a = pt(i / N), b = pt((i + 1) / N); c.strokeStyle = rgba(col, .85); c.lineWidth = w0 + (w1 - w0) * i / N; c.beginPath(); c.moveTo(a[0], a[1]); c.lineTo(b[0], b[1]); c.stroke(); }
    c.shadowBlur = 0; c.strokeStyle = 'rgba(255,255,255,.55)'; c.lineWidth = .8; c.beginPath(); c.moveTo(x0, y0); c.quadraticCurveTo(mx, my, x1, y1); c.stroke();
    const ph = o.phase ?? .3, k = o.pulses ?? 3;
    for (let j = 0; j < k; j++) { const t = (ph + j / k) % 1, p = pt(t); bubble(c, p[0], p[1], 2.6 + 2 * (1 - t), col, { glow: 10, core: .7 }); }
    c.restore(); return pt;
  }
  // bubble knob: glass sphere, LED-dot value ring (alien), droplet pointer
  function knob(c, x, y, r, v, col, o = {}) {
    const a0 = Math.PI * .75, a1 = Math.PI * 2.25, n = o.dots ?? 25;
    for (let i = 0; i < n; i++) { const t = i / (n - 1), a = a0 + (a1 - a0) * t, on = t <= v + 1e-6;
      c.beginPath(); c.arc(x + Math.cos(a) * (r + 7), y + Math.sin(a) * (r + 7), on ? 2.1 : 1.5, 0, 7);
      c.fillStyle = on ? col : (o.dark ? 'rgba(125,255,212,.16)' : 'rgba(11,90,166,.18)'); c.shadowColor = col; c.shadowBlur = on ? 6 : 0; c.fill(); }
    c.shadowBlur = 0;
    if (o.mod) { c.strokeStyle = rgba(o.mod, .9); c.lineWidth = 2.5; c.beginPath(); c.arc(x, y, r + 12, a0 + (a1 - a0) * v, a0 + (a1 - a0) * Math.min(1, v + o.modAmt)); c.stroke(); }
    const g = c.createRadialGradient(x - r * .3, y - r * .4, r * .1, x, y, r);
    g.addColorStop(0, '#ffffff'); g.addColorStop(.45, o.dark ? '#7fb8d0' : '#d9f3ff'); g.addColorStop(1, o.dark ? '#123a52' : '#6fb7e0');
    c.save(); c.shadowColor = 'rgba(0,50,100,.45)'; c.shadowBlur = 8; c.shadowOffsetY = 3; c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill(); c.restore();
    c.strokeStyle = 'rgba(255,255,255,.9)'; c.lineWidth = 1; c.beginPath(); c.arc(x, y, r - .5, 0, 7); c.stroke();
    const a = a0 + (a1 - a0) * v, px = x + Math.cos(a) * r * .62, py = y + Math.sin(a) * r * .62;
    c.save(); c.shadowColor = col; c.shadowBlur = 8; c.fillStyle = col; c.beginPath(); c.arc(px, py, r * .17, 0, 7); c.fill(); c.restore();
    c.fillStyle = 'rgba(255,255,255,.85)'; c.beginPath(); c.ellipse(x - r * .25, y - r * .45, r * .42, r * .2, -.4, 0, 7); c.fill();
    if (o.label) label(c, o.label, x, y + r + 22, o.dark ? '#9cc6dc' : '#3a6683', 10.5, 'center', '600');
    if (o.value) label(c, o.value, x, y + r + 35, o.dark ? '#7dffd4' : '#0b5aa6', 10, 'center');
  }

  // ---------- lineage pond: sounds as bubbles rising from a seed pod ----------
  function lineage(seed, gens = 6) {
    const R = rng(seed), nodes = [{ id: 0, g: 0, x: 0, p: -1, d: 0, h: 0 }];
    let front = [0];
    for (let g = 1; g <= gens; g++) {
      const nf = [];
      front.forEach((pi, k) => {
        const p = nodes[pi], kids = g === 1 ? 5 : (k === 0 ? 4 : (R() < .55 ? 2 : 1));
        for (let i = 0; i < kids; i++) {
          const d = .15 + R() * .85; const n = { id: nodes.length, g, p: pi, d, x: p.x + (i - (kids - 1) / 2) * (g === 1 ? .34 : .16 / Math.sqrt(g)) + (R() - .5) * .05, h: (p.h + (R() - .5) * 2.2 + 8) % 8 };
          nodes.push(n); if (i === 0 || R() < .25) nf.push(n.id);
        }
      });
      front = nf.slice(0, 4);
    }
    return nodes;
  }
  function pond(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, dark = !!o.dark;
    let g = c.createLinearGradient(0, 0, 0, h);
    if (dark) { g.addColorStop(0, '#0b2c4f'); g.addColorStop(.5, '#061a33'); g.addColorStop(1, '#020b18'); }
    else { g.addColorStop(0, '#d5f6ff'); g.addColorStop(.18, '#7fd8f8'); g.addColorStop(.6, '#1797cc'); g.addColorStop(1, '#06507f'); }
    c.fillStyle = g; c.fillRect(0, 0, w, h);
    // light shafts
    c.save(); c.globalCompositeOperation = 'lighter';
    for (let i = 0; i < 5; i++) { const x = w * (.15 + i * .19); const sg = c.createLinearGradient(x, 0, x + 60, h);
      sg.addColorStop(0, `rgba(255,255,255,${dark ? .05 : .16})`); sg.addColorStop(1, 'rgba(255,255,255,0)');
      c.fillStyle = sg; c.beginPath(); c.moveTo(x - 20, 0); c.lineTo(x + 40, 0); c.lineTo(x + 140, h); c.lineTo(x + 40, h); c.fill(); }
    c.restore();
    caustics(c, w, h, 7, dark ? .06 : .14);
    // surface line (the "now" generation lives near it)
    const surf = o.surface ?? 34;
    c.strokeStyle = dark ? 'rgba(125,255,212,.35)' : 'rgba(255,255,255,.9)'; c.lineWidth = 2; c.beginPath();
    for (let x = 0; x <= w; x += 6) c.lineTo(x, surf + Math.sin(x / 38) * 2.5); c.stroke();
    floaters(c, w, h, 46, 3, dark ? .25 : .45, 6);
    // generation rulers (terminal data)
    const gens = o.gens ?? 6, base = h - 46, top = surf + 40, rowH = (base - top) / gens;
    for (let k = 0; k <= gens; k++) { const y = base - k * rowH;
      c.strokeStyle = dark ? 'rgba(125,255,212,.12)' : 'rgba(255,255,255,.28)'; c.setLineDash([2, 6]); c.beginPath(); c.moveTo(46, y); c.lineTo(w - 10, y); c.stroke(); c.setLineDash([]);
      label(c, 'G' + String(k).padStart(2, '0'), 10, y + 3, dark ? '#7dffd4' : 'rgba(255,255,255,.95)', 10); }
    const nodes = lineage(o.seed ?? 11, gens); let mn = 1e9, mx = -1e9; nodes.forEach(n => { mn = Math.min(mn, n.x); mx = Math.max(mx, n.x); });
    const L = o.left ?? 80, Rr = w - (o.right ?? 60); const P = n => [L + (n.x - mn) / ((mx - mn) || 1) * (Rr - L), base - n.g * rowH];
    // veins parent->child
    nodes.forEach(n => { if (n.p < 0) return; const a = P(nodes[n.p]), b = P(n);
      const col = HUES[Math.round(n.h) % 8];
      c.save(); c.lineCap = 'round'; c.shadowColor = col; c.shadowBlur = dark ? 10 : 4;
      const grad = c.createLinearGradient(a[0], a[1], b[0], b[1]); grad.addColorStop(0, rgba(HUES[Math.round(nodes[n.p].h) % 8], .85)); grad.addColorStop(1, rgba(col, .85));
      c.strokeStyle = grad; c.lineWidth = Math.max(1.2, 5 - n.g * .6);
      c.beginPath(); c.moveTo(a[0], a[1]); c.bezierCurveTo(a[0], a[1] - rowH * .55, b[0], b[1] + rowH * .6, b[0], b[1]); c.stroke(); c.restore(); });
    // seed pod
    const sp = P(nodes[0]);
    c.save(); c.shadowColor = '#b4ff39'; c.shadowBlur = 24;
    let pg = c.createRadialGradient(sp[0] - 6, sp[1] - 8, 2, sp[0], sp[1], 26); pg.addColorStop(0, '#f4ffd0'); pg.addColorStop(.5, '#9ee23a'); pg.addColorStop(1, '#2f8a2a');
    c.fillStyle = pg; c.beginPath(); c.ellipse(sp[0], sp[1], 22, 26, 0, 0, 7); c.fill(); c.restore();
    c.strokeStyle = 'rgba(20,70,20,.5)'; c.lineWidth = 1; for (let i = -2; i <= 2; i++) { c.beginPath(); c.moveTo(sp[0] + i * 6, sp[1] - 24); c.quadraticCurveTo(sp[0] + i * 9, sp[1], sp[0] + i * 6, sp[1] + 24); c.stroke(); }
    c.fillStyle = 'rgba(255,255,255,.8)'; c.beginPath(); c.ellipse(sp[0] - 7, sp[1] - 12, 6, 3, -.5, 0, 7); c.fill();
    label(c, o.seedName || 'SEED · glass-pad', sp[0] + 32, sp[1] + 4, dark ? '#c9f75f' : '#ffffff', 11);
    const sel = o.sel ?? nodes.filter(n => n.g === gens - 1)[0].id, cmp = o.cmp ?? nodes.filter(n => n.g === gens - 2)[2]?.id;
    nodes.slice(1).forEach(n => { const p = P(n), r = 7 + (1 - n.g / (gens + 2)) * 10 * (.6 + n.d * .5), col = HUES[Math.round(n.h) % 8];
      bubble(c, p[0], p[1], r, col, { glow: dark ? 14 : 6, core: dark ? .35 : .22 });
      if (n.lock || n.id % 9 === 4) { c.fillStyle = '#fff'; c.font = '700 9px Avenir Next'; c.fillText('★', p[0] + r - 2, p[1] - r + 4); } });
    // selected + compare
    [[sel, '#ffffff', 'NOW'], [cmp, '#ff4fd8', 'B']].forEach(([id, rc, t]) => { if (id == null) return; const n = nodes[id], p = P(n);
      c.save(); c.shadowColor = rc; c.shadowBlur = 14; c.strokeStyle = rc; c.lineWidth = 2.2; c.beginPath(); c.arc(p[0], p[1], 22, 0, 7); c.stroke(); c.restore();
      c.fillStyle = rc === '#ffffff' ? 'rgba(4,40,70,.75)' : 'rgba(80,0,60,.75)'; const tw = t.length * 7 + 10; c.beginPath(); c.roundRect(p[0] - tw / 2, p[1] - 42, tw, 15, 8); c.fill();
      label(c, t, p[0], p[1] - 31, rc, 10, 'center'); });
    // morph thread A->B
    if (o.morph && cmp != null) { const a = P(nodes[sel]), b = P(nodes[cmp]); vein(c, a[0], a[1], b[0], b[1], '#ff4fd8', { bend: .2, phase: .35, pulses: 1, w0: 2, w1: 2, glow: 12 });
      const t = .38, m = [(a[0] * (1 - t) + b[0] * t), (a[1] * (1 - t) + b[1] * t) - 14]; bubble(c, m[0], m[1], 9, '#ffffff', { glow: 16, core: .5, ring: '#ff4fd8' });
      label(c, 'MORPH 38%', m[0] + 14, m[1] - 10, dark ? '#ff9ff0' : '#ffffff', 10); }
    // ripples where new children are growing
    if (o.grow) { const n = nodes[sel], p = P(n); for (let i = 1; i <= 3; i++) { c.strokeStyle = `rgba(255,255,255,${.5 - i * .12})`; c.lineWidth = 1.5; c.beginPath(); c.ellipse(p[0], p[1] - rowH * .9, 14 * i, 5 * i, 0, 0, 7); c.stroke(); }
      for (let i = -1; i <= 1; i++) { c.setLineDash([3, 4]); c.strokeStyle = 'rgba(255,255,255,.7)'; c.beginPath(); c.arc(p[0] + i * 34, p[1] - rowH * .9, 8, 0, 7); c.stroke(); c.setLineDash([]); } }
    return { nodes, P };
  }

  // ---------- 2.5D parameter space (terminal well): sounds as points over a perspective floor ----------
  function space(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h; wellBg(c, w, h, { grid: 0, top: o.light ? '#0d4766' : '#0a2e45', bot: '#020c16' });
    const R = rng(o.seed ?? 5), yaw = o.yaw ?? .62, pit = o.pitch ?? .5, cx = w / 2, cy = h * .62, S = Math.min(w, h) * (o.scale ?? .56);
    const proj = (x, y, z) => { const X = x * Math.cos(yaw) - y * Math.sin(yaw), Y = x * Math.sin(yaw) + y * Math.cos(yaw); return [cx + X * S, cy + Y * S * pit - z * S * .9, Y]; };
    // floor grid
    c.lineWidth = 1;
    for (let i = -5; i <= 5; i++) { const t = i / 10;
      let a = proj(t, -.5, 0), b = proj(t, .5, 0); c.strokeStyle = rgba('#7dffd4', i === 0 ? .3 : .12); c.beginPath(); c.moveTo(a[0], a[1]); c.lineTo(b[0], b[1]); c.stroke();
      a = proj(-.5, t, 0); b = proj(.5, t, 0); c.beginPath(); c.moveTo(a[0], a[1]); c.lineTo(b[0], b[1]); c.stroke(); }
    // density terrain (soft contour ridges)
    const f = (x, y) => .18 * Math.exp(-((x - .15) ** 2 + (y + .1) ** 2) * 14) + .12 * Math.exp(-((x + .2) ** 2 + (y - .2) ** 2) * 20) + .06 * Math.exp(-((x + .05) ** 2 + (y + .3) ** 2) * 30);
    for (let j = -10; j <= 10; j++) { const yy = j / 20; c.beginPath();
      for (let i = -20; i <= 20; i++) { const xx = i / 40, p = proj(xx, yy, f(xx, yy)); i === -20 ? c.moveTo(p[0], p[1]) : c.lineTo(p[0], p[1]); }
      c.strokeStyle = rgba('#2fe6d6', .22 + .02 * (10 - Math.abs(j))); c.stroke(); }
    // axes
    const ax = [[[-.5, -.5, 0], [.55, -.5, 0], o.ax?.[0] || 'BRIGHT'], [[-.5, -.5, 0], [-.5, .55, 0], o.ax?.[1] || 'MOTION'], [[-.5, -.5, 0], [-.5, -.5, .5], o.ax?.[2] || 'GRIT']];
    ax.forEach(([a, b, t]) => { const p = proj(...a), q = proj(...b); c.strokeStyle = '#9ff3ff'; c.lineWidth = 1.4; c.beginPath(); c.moveTo(p[0], p[1]); c.lineTo(q[0], q[1]); c.stroke(); label(c, t, q[0] + 4, q[1] - 4, '#9ff3ff', 10); });
    // points
    const pts = []; for (let i = 0; i < (o.n ?? 46); i++) { const x = (R() - .5) * .9, y = (R() - .5) * .9; pts.push([x, y, f(x, y) + R() * .2, HUES[(i * 3) % 8]]); }
    pts.sort((a, b) => proj(...a)[2] - proj(...b)[2]);
    pts.forEach(([x, y, z, col]) => { const p = proj(x, y, z), q = proj(x, y, 0);
      c.strokeStyle = rgba(col, .35); c.lineWidth = 1; c.beginPath(); c.moveTo(p[0], p[1]); c.lineTo(q[0], q[1]); c.stroke();
      c.fillStyle = rgba(col, .25); c.beginPath(); c.ellipse(q[0], q[1], 4, 1.6, 0, 0, 7); c.fill();
      bubble(c, p[0], p[1], 3.5 + z * 14, col, { glow: 10, core: .45 }); });
    // morph path + probe
    const A = [-.25, .18, .16], B = [.22, -.12, .3]; const pa = proj(...A), pb = proj(...B);
    c.save(); c.setLineDash([4, 4]); c.strokeStyle = '#ff4fd8'; c.shadowColor = '#ff4fd8'; c.shadowBlur = 10; c.lineWidth = 2; c.beginPath(); c.moveTo(pa[0], pa[1]);
    const ctrl = proj(0, .2, .55); c.quadraticCurveTo(ctrl[0], ctrl[1], pb[0], pb[1]); c.stroke(); c.restore();
    bubble(c, pa[0], pa[1], 11, '#ffffff', { glow: 16, core: .5, ring: '#ffffff' }); label(c, 'A · NOW', pa[0] - 20, pa[1] - 18, '#ffffff', 10);
    bubble(c, pb[0], pb[1], 11, '#ff4fd8', { glow: 16, core: .5, ring: '#ff4fd8' }); label(c, 'B', pb[0] + 16, pb[1] + 4, '#ff9ff0', 10);
    const pr = proj(-.02, .1, .4); c.strokeStyle = '#c9f75f'; c.lineWidth = 1; c.beginPath(); c.moveTo(pr[0] - 16, pr[1]); c.lineTo(pr[0] + 16, pr[1]); c.moveTo(pr[0], pr[1] - 16); c.lineTo(pr[0], pr[1] + 16); c.stroke();
    c.beginPath(); c.arc(pr[0], pr[1], 9, 0, 7); c.stroke(); const pf = proj(-.02, .1, 0); c.setLineDash([2, 3]); c.beginPath(); c.moveTo(pr[0], pr[1]); c.lineTo(pf[0], pf[1]); c.stroke(); c.setLineDash([]);
    label(c, 'PROBE  x.48 y.61 z.40', pr[0] + 14, pr[1] - 12, '#c9f75f', 10);
    if (!o.bare) { label(c, 'PARAMETER SPACE · 3 MACROS · 46 SPECIMENS', 12, 18, '#7dffd4', 10); label(c, 'ORBIT ⌥DRAG   ZOOM ⌘WHEEL   DROP PROBE = PLAY', 12, h - 10, '#2e8c77', 9.5); }
  }

  // ---------- waveform in a well ----------
  function wave(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, R = rng(o.seed ?? 2);
    if (!o.noBg) wellBg(c, w, h, { step: 999 });
    const col = o.col || '#7dffd4', mid = h / 2; let env = 0;
    c.save(); c.shadowColor = col; c.shadowBlur = o.glow ?? 6;
    for (let x = 0; x < w; x += o.step || 2) { const t = x / w; env = .25 + .7 * Math.abs(Math.sin(t * (o.beats || 8) * Math.PI)) ** 3 * (.6 + R() * .4);
      const a = env * (h * .44) * (.55 + R() * .45); const hue = o.rainbow ? HUES[Math.floor(t * 8 + R() * 1.5) % 8] : col;
      c.fillStyle = rgba(hue, .9); c.fillRect(x, mid - a, (o.step || 2) - .6, a * 2); }
    c.restore();
  }
  function spectrum(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, R = rng(o.seed ?? 4); if (!o.noBg) wellBg(c, w, h, { step: 40 });
    const pts = []; for (let x = 0; x <= w; x += 3) { const t = x / w; pts.push([x, h - (h * .15 + h * .55 * Math.exp(-((t - .18) ** 2) * 30) + h * .25 * Math.exp(-((t - .55) ** 2) * 60) + R() * h * .07 - t * h * .1)]); }
    let g = c.createLinearGradient(0, 0, 0, h); g.addColorStop(0, rgba(o.col || '#2fe6d6', .55)); g.addColorStop(1, rgba(o.col || '#2fe6d6', 0));
    c.beginPath(); c.moveTo(0, h); pts.forEach(p => c.lineTo(...p)); c.lineTo(w, h); c.fillStyle = g; c.fill();
    c.save(); c.shadowColor = o.col || '#2fe6d6'; c.shadowBlur = 8; c.strokeStyle = o.col || '#2fe6d6'; c.lineWidth = 1.6; c.beginPath(); pts.forEach((p, i) => i ? c.lineTo(...p) : c.moveTo(...p)); c.stroke(); c.restore();
  }

  // ---------- Tune: pitch droplets ----------
  function pitch(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, R = rng(o.seed ?? 9), dark = o.dark ?? true;
    wellBg(c, w, h, { step: 999, top: '#082a3c', bot: '#020d16' });
    const lo = o.lo ?? 54, hi = o.hi ?? 68, rows = hi - lo, kw = 34, rh = (h - 20) / rows, y = n => h - 10 - (n - lo) * rh;
    const scale = [0, 2, 3, 5, 7, 8, 10], key = 9; // A minor
    for (let n = lo; n < hi; n++) { const pc = ((n - key) % 12 + 12) % 12, ins = scale.includes(pc), yy = y(n + 1);
      c.fillStyle = ins ? 'rgba(47,230,214,.07)' : 'rgba(0,0,0,.18)'; c.fillRect(kw, yy, w - kw, rh);
      c.strokeStyle = 'rgba(125,255,212,.06)'; c.beginPath(); c.moveTo(kw, yy + .5); c.lineTo(w, yy + .5); c.stroke();
      const black = [1, 3, 6, 8, 10].includes(n % 12); c.fillStyle = black ? '#0b3346' : '#cfeef8'; c.fillRect(0, yy + .5, kw - 4, rh - 1);
      if (ins) { c.save(); c.shadowColor = '#ff4fd8'; c.shadowBlur = 6; c.fillStyle = '#ff4fd8'; c.fillRect(kw - 4, yy + 1, 3, rh - 2); c.restore(); }
      if (n % 12 === 9) label(c, 'A' + (Math.floor(n / 12) - 1), 4, yy + rh - 3, black ? '#9ff3ff' : '#0b2a40', 8.5); }
    const notes = o.notes || [[.04, .16, 57, -28], [.17, .30, 60, 18], [.31, .40, 62, -12], [.41, .58, 64, 31], [.60, .70, 62, -7], [.71, .90, 60, 22], [.91, .99, 57, -15]];
    const X = t => kw + t * (w - kw - 6);
    notes.forEach(([a, b, n, cents], i) => { const x0 = X(a), x1 = X(b), yc = y(n + .5), yd = yc - cents / 100 * rh;
      // original (ghost) droplet
      c.fillStyle = 'rgba(159,243,255,.12)'; c.strokeStyle = 'rgba(159,243,255,.35)'; c.lineWidth = 1; c.beginPath(); c.roundRect(x0, yd - rh * .42, x1 - x0, rh * .84, rh * .42); c.fill(); c.stroke();
      // corrected droplet (gel)
      const g = c.createLinearGradient(0, yc - rh * .5, 0, yc + rh * .5); g.addColorStop(0, '#ffb3f3'); g.addColorStop(.5, '#ff4fd8'); g.addColorStop(1, '#a3128a');
      c.save(); c.shadowColor = '#ff4fd8'; c.shadowBlur = 10; c.fillStyle = g; c.beginPath(); c.roundRect(x0, yc - rh * .46, x1 - x0, rh * .92, rh * .46); c.fill(); c.restore();
      c.fillStyle = 'rgba(255,255,255,.6)'; c.beginPath(); c.roundRect(x0 + 4, yc - rh * .4, x1 - x0 - 8, rh * .3, rh * .15); c.fill();
      if (i === 3) { c.strokeStyle = '#fff'; c.lineWidth = 1.6; c.beginPath(); c.roundRect(x0 - 2, yc - rh * .6, x1 - x0 + 4, rh * 1.2, rh * .6); c.stroke();
        label(c, '+31¢ → 0¢  E4  SPEED 12ms  VIB 80%', x0, yc - rh * .8, '#ffffff', 9.5); }
      if (cents && Math.abs(cents) > 9) { c.strokeStyle = 'rgba(255,255,255,.45)'; c.setLineDash([2, 2]); c.beginPath(); c.moveTo((x0 + x1) / 2, yd); c.lineTo((x0 + x1) / 2, yc); c.stroke(); c.setLineDash([]); } });
    // raw pitch trace (detected) and corrected trace
    const trace = (corr, col, wdt, gl) => { c.save(); c.shadowColor = col; c.shadowBlur = gl; c.strokeStyle = col; c.lineWidth = wdt; c.beginPath(); let first = true;
      notes.forEach(([a, b, n, cents], i) => { for (let t = a; t <= b; t += .002) { const u = (t - a) / (b - a); const scoop = (1 - Math.min(1, u * 6)) * (i ? (notes[i - 1][2] - n) * .7 : -1.2);
        const vib = Math.sin(t * 260) * .22 * Math.min(1, u * 3); const pv = corr ? n + .5 + scoop * .25 + vib * .8 : n + .5 + cents / 100 + scoop + vib + (R() - .5) * .05;
        const px = X(t), py = y(pv); first ? c.moveTo(px, py) : c.lineTo(px, py); first = false; } first = true; }); c.stroke(); c.restore(); };
    trace(false, 'rgba(159,243,255,.55)', 1.2, 0); trace(true, '#ffffff', 1.8, 8);
    if (o.lanes !== false) label(c, 'VOICE · A MINOR · FLEX 22¢ · HUMANIZE 40%', kw + 8, 14, '#7dffd4', 10);
  }

  // ---------- spring curve (motion spec) ----------
  function springCurve(response, damping) {
    const w0 = 2 * Math.PI / response, z = damping;
    return t => { if (z < 1) { const wd = w0 * Math.sqrt(1 - z * z); return 1 - Math.exp(-z * w0 * t) * (Math.cos(wd * t) + z * w0 / wd * Math.sin(wd * t)); } return 1 - Math.exp(-w0 * t) * (1 + w0 * t); };
  }
  function springPlot(cv, specs, o = {}) {
    const c = setup(cv), w = c.w, h = c.h; wellBg(c, w, h, { step: 30 });
    const T = o.T ?? 1.2, pad = 26, X = t => pad + t / T * (w - pad * 2), Y = v => h - pad - v * (h - pad * 2) * .78;
    c.strokeStyle = 'rgba(255,255,255,.25)'; c.setLineDash([3, 4]); c.beginPath(); c.moveTo(pad, Y(1)); c.lineTo(w - pad, Y(1)); c.stroke(); c.setLineDash([]);
    label(c, '1.0', 4, Y(1) + 3, '#7dffd4', 9); label(c, `${T}s`, w - pad - 10, h - 8, '#7dffd4', 9); label(c, '0', pad - 2, h - 8, '#7dffd4', 9);
    specs.forEach(([resp, damp, col, name], i) => { const f = springCurve(resp, damp); c.save(); c.shadowColor = col; c.shadowBlur = 8; c.strokeStyle = col; c.lineWidth = 2; c.beginPath();
      for (let k = 0; k <= 200; k++) { const t = k / 200 * T, v = f(t); k ? c.lineTo(X(t), Y(v)) : c.moveTo(X(t), Y(v)); } c.stroke(); c.restore();
      label(c, name, w - pad - 150, 18 + i * 14, col, 10); });
  }

  // static meters: bubble column (levels rise as bubbles in a liquid tube)
  function tube(c, x, y, w, h, v, col, o = {}) {
    c.save(); c.beginPath(); c.roundRect(x, y, w, h, w / 2); c.clip();
    let g = c.createLinearGradient(x, 0, x + w, 0); g.addColorStop(0, 'rgba(255,255,255,.55)'); g.addColorStop(.5, 'rgba(200,240,255,.25)'); g.addColorStop(1, 'rgba(255,255,255,.5)');
    c.fillStyle = o.dark ? 'rgba(2,20,30,.85)' : g; c.fillRect(x, y, w, h);
    const ly = y + h * (1 - v); g = c.createLinearGradient(0, ly, 0, y + h); g.addColorStop(0, mix(col, '#ffffff', .35)); g.addColorStop(1, mix(col, '#003040', .35));
    c.fillStyle = g; c.fillRect(x, ly, w, h); c.fillStyle = 'rgba(255,255,255,.65)'; c.fillRect(x, ly, w, 1.5);
    const R = rng(Math.floor(x * 7 + y)); for (let i = 0; i < 6; i++) { const yy = ly + R() * (y + h - ly); bubble(c, x + w * (.25 + R() * .5), yy, 1 + R() * w * .14, '#ffffff'); }
    c.fillStyle = 'rgba(255,255,255,.55)'; c.fillRect(x + w * .18, y + 3, w * .16, h - 6); c.restore();
    c.strokeStyle = o.dark ? 'rgba(125,255,212,.35)' : 'rgba(11,90,166,.35)'; c.lineWidth = 1; c.beginPath(); c.roundRect(x + .5, y + .5, w - 1, h - 1, w / 2); c.stroke();
    if (o.peak != null) { const py = y + h * (1 - o.peak); c.fillStyle = '#ffffff'; c.shadowColor = col; c.shadowBlur = 6; c.fillRect(x + 2, py, w - 4, 2); c.shadowBlur = 0; }
  }
  // ---------- genome: parameters as gene beads on strands (terminal well) ----------
  const GENES = [
    ['OSC', 14, false, .55], ['WAVE', 10, false, .4], ['FILTER', 9, true, .0], ['ENV', 12, false, .7],
    ['MOTION', 8, false, .85], ['FX', 11, false, .3], ['PITCH', 6, true, .0], ['SPACE', 7, false, .5]];
  function genome(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, R = rng(o.seed ?? 21); wellBg(c, w, h, { step: 999 });
    const groups = o.groups || GENES, top = o.top ?? 30, rowH = o.rowH ?? 30, bx = 74, bw = w - bx - 70;
    if (!o.bare) label(c, 'GENOME · 214 PARAMS · 8 STRANDS · 2 LOCKED', 10, 16, '#7dffd4', 10);
    const beadPos = {};
    groups.forEach(([name, n, locked, rate], gi) => { const y = top + gi * rowH + rowH / 2;
      label(c, name, 10, y + 4, locked ? '#2e8c77' : '#9ff3ff', 10.5);
      // strand: a slightly wavy double helix line
      c.strokeStyle = rgba('#2fe6d6', locked ? .15 : .35); c.lineWidth = 1;
      for (const s of [-1, 1]) { c.beginPath(); for (let x = 0; x <= bw; x += 4) { const yy = y + s * 4 * Math.sin(x / 14 + gi); x ? c.lineTo(bx + x, yy) : c.moveTo(bx + x, yy); } c.stroke(); }
      for (let i = 0; i < n; i++) { const v = R(), x = bx + (i + .5) * bw / n, col = locked ? '#2e8c77' : mix('#2fe6d6', v > .5 ? '#c9f75f' : '#4fb8ff', Math.abs(v - .5) * 2);
        const changed = !locked && R() < rate * .45; bubble(c, x, y, 4 + v * 5, col, { glow: changed ? 12 : 4, core: .5 });
        if (changed) { c.strokeStyle = '#ff4fd8'; c.lineWidth = 1.2; c.beginPath(); c.arc(x, y, 12, 0, 7); c.stroke(); }
        beadPos[name + i] = [x, y]; }
      if (locked) { c.fillStyle = '#7dffd4'; c.font = '11px Menlo'; c.fillText('⊘ LOCK', w - 62, y + 4); }
      else { // mutation-rate tube (horizontal)
        c.fillStyle = 'rgba(125,255,212,.12)'; c.beginPath(); c.roundRect(w - 62, y - 4, 52, 8, 4); c.fill();
        c.save(); c.shadowColor = '#b4ff39'; c.shadowBlur = 6; c.fillStyle = '#b4ff39'; c.beginPath(); c.roundRect(w - 62, y - 4, 52 * rate, 8, 4); c.fill(); c.restore(); } });
    if (o.mods !== false) { const my = top + groups.length * rowH + 34;
      const mods = [['LFO·1', '#2fe6d6', 'MOTION2', 110], ['ENV·2', '#c9f75f', 'FX5', 200], ['VOICE', '#ff4fd8', 'OSC9', 290]];
      mods.forEach(([t, col, tgt, x], i) => { const p = beadPos[tgt]; if (!p) return;
        vein(c, x, my, p[0], p[1], col, { bend: -.25 + i * .15, phase: .2 + i * .27, w0: 5, w1: 1.4 });
        // jelly modulator
        c.save(); c.shadowColor = col; c.shadowBlur = 16; const g = c.createRadialGradient(x - 5, my - 6, 2, x, my, 18); g.addColorStop(0, '#ffffff'); g.addColorStop(.4, rgba(col, .8)); g.addColorStop(1, rgba(col, .2));
        c.fillStyle = g; c.beginPath(); c.ellipse(x, my, 22, 16, 0, Math.PI, 0); c.quadraticCurveTo(x + 22, my + 8, x, my + 8); c.quadraticCurveTo(x - 22, my + 8, x - 22, my); c.fill(); c.restore();
        c.strokeStyle = rgba(col, .8); c.lineWidth = 1.2; for (let k = -2; k <= 2; k++) { c.beginPath(); c.moveTo(x + k * 7, my + 8); c.quadraticCurveTo(x + k * 7 + 4, my + 16, x + k * 6, my + 24); c.stroke(); }
        label(c, t, x, my + 38, col, 10, 'center'); });
    }
    return beadPos;
  }
  function xypad(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h; wellBg(c, w, h, { step: 16 });
    const corners = o.corners || [['g5-c', '#ffffff'], ['g4-b', '#ff4fd8'], ['g3-a', '#2fe6d6'], ['seed', '#b4ff39']];
    const pos = [[14, 14], [w - 14, 14], [14, h - 14], [w - 14, h - 14]];
    const px = o.x ?? w * .38, py = o.y ?? h * .42;
    corners.forEach(([t, col], i) => { const [x, y] = pos[i]; const d = Math.hypot(px - x, py - y);
      const g = c.createRadialGradient(x, y, 0, x, y, w * .8); g.addColorStop(0, rgba(col, .35)); g.addColorStop(1, rgba(col, 0)); c.fillStyle = g; c.fillRect(0, 0, w, h);
      bubble(c, x, y, 7, col, { glow: 10, core: .6 }); label(c, t, x + (i % 2 ? -12 : 12), y + (i < 2 ? 16 : -8), col, 9, i % 2 ? 'right' : 'left');
      c.strokeStyle = rgba(col, .5 * (1 - d / (w * 1.1))); c.lineWidth = 1; c.beginPath(); c.moveTo(x, y); c.lineTo(px, py); c.stroke(); });
    bubble(c, px, py, 10, '#ffffff', { glow: 18, core: .5, ring: '#c9f75f' });
  }
  function keys(cv, o = {}) {
    const c = setup(cv), w = c.w, h = c.h, n = o.n ?? 22, kw = w / n, lit = o.lit || [5, 9, 12];
    for (let i = 0; i < n; i++) { const x = i * kw; const on = lit.includes(i);
      const g = c.createLinearGradient(0, 0, 0, h); g.addColorStop(0, on ? '#ffd6f7' : '#ffffff'); g.addColorStop(1, on ? '#ff4fd8' : '#cfe9f7');
      c.fillStyle = g; c.beginPath(); c.roundRect(x + .5, 0, kw - 1, h, [0, 0, 5, 5]); c.fill(); c.strokeStyle = 'rgba(11,90,166,.3)'; c.stroke(); }
    const bl = [0, 1, 3, 4, 5]; for (let i = 0; i < n - 1; i++) { if (!bl.includes(i % 7)) continue; const x = (i + 1) * kw - kw * .3;
      const g = c.createLinearGradient(0, 0, 0, h * .6); g.addColorStop(0, '#2b5a78'); g.addColorStop(1, '#06223f'); c.fillStyle = g; c.beginPath(); c.roundRect(x, 0, kw * .6, h * .6, [0, 0, 3, 3]); c.fill();
      c.fillStyle = 'rgba(255,255,255,.35)'; c.fillRect(x + 2, 2, kw * .6 - 4, h * .2); }
  }
  // ---------- liquid orb: a glass sphere filled with glowing liquid ----------
  // o: style aero|alien|flat, level 0..1, col (liquid), col2 (second liquid, mixes in by mix 0..1),
  // strata [[col, frac]...] (layers bottom-up), wave {amp, freq, phase}, bubbles n, core col,
  // ticks n (rim ring), tilt radians (slosh), swirl 0..1, label
  function orb(c, x, y, r, o = {}) {
    const st = o.style || 'aero', lv = o.level ?? .6, R = rng(o.seed ?? 3), tilt = o.tilt ?? 0;
    const col = o.col || '#2fe6d6';
    // frame / socket
    if (st === 'alien') {
      c.save(); c.shadowColor = rgba(col, .6); c.shadowBlur = 24;
      let g = c.createRadialGradient(x - r * .3, y - r * .4, r * .2, x, y, r * 1.22); g.addColorStop(0, '#5d6f80'); g.addColorStop(.7, '#1a2532'); g.addColorStop(1, '#070b11');
      c.fillStyle = g; c.beginPath(); for (let i = 0; i < 8; i++) { const a = i / 8 * Math.PI * 2 + Math.PI / 8; c.lineTo(x + Math.cos(a) * r * 1.2, y + Math.sin(a) * r * 1.2); } c.closePath(); c.fill(); c.restore();
      c.strokeStyle = rgba(col, .8); c.lineWidth = 1; c.beginPath(); for (let i = 0; i < 8; i++) { const a = i / 8 * Math.PI * 2 + Math.PI / 8; c.lineTo(x + Math.cos(a) * r * 1.12, y + Math.sin(a) * r * 1.12); } c.closePath(); c.stroke();
      for (let i = 0; i < 8; i++) { const a = i / 8 * Math.PI * 2; c.fillStyle = '#8fa3ba'; c.beginPath(); c.arc(x + Math.cos(a) * r * 1.07, y + Math.sin(a) * r * 1.07, 1.8, 0, 7); c.fill(); }
    } else if (st === 'aero') {
      c.save(); c.shadowColor = 'rgba(0,60,120,.45)'; c.shadowBlur = 18; c.shadowOffsetY = r * .12; c.fillStyle = 'rgba(255,255,255,.35)'; c.beginPath(); c.arc(x, y, r * 1.02, 0, 7); c.fill(); c.restore();
    }
    // ticks ring (length/time)
    if (o.ticks) { for (let i = 0; i < o.ticks; i++) { const a = -Math.PI / 2 + i / o.ticks * Math.PI * 2, big = i % 4 === 0, on = i / o.ticks <= (o.tickOn ?? 1);
      c.strokeStyle = on ? (st === 'aero' ? '#0b5aa6' : col) : 'rgba(127,160,190,.35)'; c.lineWidth = big ? 2 : 1;
      c.beginPath(); c.moveTo(x + Math.cos(a) * (r + 6), y + Math.sin(a) * (r + 6)); c.lineTo(x + Math.cos(a) * (r + (big ? 14 : 10)), y + Math.sin(a) * (r + (big ? 14 : 10))); c.stroke(); } }
    c.save(); c.beginPath(); c.arc(x, y, r, 0, 7); c.clip();
    // interior (empty glass)
    let g = c.createRadialGradient(x, y - r * .3, r * .1, x, y, r);
    if (st === 'aero') { g.addColorStop(0, 'rgba(255,255,255,.55)'); g.addColorStop(1, 'rgba(150,210,240,.55)'); }
    else if (st === 'alien') { g.addColorStop(0, '#0b1d2a'); g.addColorStop(1, '#02070c'); }
    else { g.addColorStop(0, '#13202b'); g.addColorStop(1, '#13202b'); }
    c.fillStyle = g; c.fillRect(x - r, y - r, r * 2, r * 2);
    // liquid body with tilted wavy surface
    const surfY = y + r - lv * 2 * r, wv = o.wave || { amp: r * .04, freq: 3, phase: 0 };
    c.save(); c.translate(x, surfY); c.rotate(tilt); c.beginPath(); c.moveTo(-r * 1.6, 0);
    for (let k = -r * 1.6; k <= r * 1.6; k += 2) c.lineTo(k, Math.sin(k / r * wv.freq * Math.PI + wv.phase) * wv.amp + (wv.amp2 ? Math.sin(k / r * 11 + 1) * wv.amp2 : 0));
    c.lineTo(r * 1.6, r * 3); c.lineTo(-r * 1.6, r * 3); c.closePath(); c.restore();
    c.save(); c.clip();
    const lc = o.col2 ? mix(col, o.col2, o.mix ?? .5) : col;
    if (o.strata) { let yy = y + r; o.strata.forEach(([sc, f]) => { const hgt = f * 2 * r; const sg = c.createLinearGradient(0, yy - hgt, 0, yy); sg.addColorStop(0, mix(sc, '#ffffff', st === 'flat' ? 0 : .25)); sg.addColorStop(1, sc); c.fillStyle = sg; c.fillRect(x - r, yy - hgt, r * 2, hgt + 1); yy -= hgt; }); }
    else if (st === 'flat') { c.fillStyle = lc; c.fillRect(x - r, y - r, r * 2, r * 2); }
    else { const lg = c.createLinearGradient(0, surfY - r * .1, 0, y + r); lg.addColorStop(0, mix(lc, '#ffffff', .35)); lg.addColorStop(.5, lc); lg.addColorStop(1, mix(lc, '#001020', .55)); c.fillStyle = lg; c.fillRect(x - r, y - r, r * 2, r * 2); }
    if (o.col2 && o.marble) { // two liquids mixing: swirl streaks
      c.globalAlpha = .55; for (let i = 0; i < 7; i++) { c.strokeStyle = i % 2 ? o.col2 : col; c.lineWidth = r * .09; c.beginPath(); const a0 = R() * 7;
        for (let t = 0; t < 1; t += .02) { const rr = r * (.15 + t * .75), a = a0 + t * 5 * (o.swirl ?? .6); c.lineTo(x + Math.cos(a) * rr, y + r * .25 + Math.sin(a) * rr * .45); } c.stroke(); } c.globalAlpha = 1; }
    if (o.swirl && !o.marble && st !== 'flat') { c.strokeStyle = 'rgba(255,255,255,.22)'; c.lineWidth = 1.4; for (let i = 0; i < 4; i++) { c.beginPath(); c.ellipse(x, y + r * .35, r * (.25 + i * .15), r * (.08 + i * .04), o.swirl * 2 + i, 0, Math.PI * 1.3); c.stroke(); } }
    // core glow (pitch/key)
    if (o.core) { c.save(); c.globalCompositeOperation = 'lighter'; const cg = c.createRadialGradient(x, y + r * .2, 0, x, y + r * .2, r * .55); cg.addColorStop(0, rgba(o.core, .95)); cg.addColorStop(.3, rgba(o.core, .45)); cg.addColorStop(1, rgba(o.core, 0)); c.fillStyle = cg; c.fillRect(x - r, y - r, r * 2, r * 2); c.restore(); }
    // bubbles (transients / notes)
    if (st !== 'flat') for (let i = 0; i < (o.bubbles ?? 6); i++) { const by = surfY + R() * (y + r - surfY); bubble(c, x + (R() - .5) * r * 1.3, by, 1 + R() * r * .07, '#ffffff', { core: .1 }); }
    else for (let i = 0; i < (o.bubbles ?? 0); i++) { c.fillStyle = 'rgba(255,255,255,.7)'; c.beginPath(); c.arc(x + (R() - .5) * r, surfY + R() * (y + r - surfY), 2, 0, 7); c.fill(); }
    c.restore();
    // surface highlight line
    c.save(); c.translate(x, surfY); c.rotate(tilt); c.strokeStyle = st === 'flat' ? 'rgba(255,255,255,.6)' : 'rgba(255,255,255,.85)'; c.lineWidth = st === 'flat' ? 1 : 1.6; c.beginPath();
    for (let k = -r; k <= r; k += 2) { const yy = Math.sin(k / r * wv.freq * Math.PI + wv.phase) * wv.amp + (wv.amp2 ? Math.sin(k / r * 11 + 1) * wv.amp2 : 0); k === -r ? c.moveTo(k, yy) : c.lineTo(k, yy); } c.stroke(); c.restore();
    // caustic / scanlines on the glass
    if (st === 'aero') { c.strokeStyle = 'rgba(255,255,255,.28)'; c.lineWidth = 1; for (let i = 0; i < 3; i++) { c.beginPath(); c.ellipse(x + (i - 1) * r * .3, y + r * .55, r * .18, r * .05, .3 * i, 0, 7); c.stroke(); } }
    if (st === 'alien') { c.fillStyle = 'rgba(125,255,212,.05)'; for (let yy = y - r; yy < y + r; yy += 3) c.fillRect(x - r, yy, r * 2, 1); }
    c.restore();
    // glass shading (outside the clip)
    if (st !== 'flat') {
      g = c.createRadialGradient(x - r * .38, y - r * .45, 0, x - r * .38, y - r * .45, r * .7); g.addColorStop(0, 'rgba(255,255,255,.9)'); g.addColorStop(.3, 'rgba(255,255,255,.35)'); g.addColorStop(1, 'rgba(255,255,255,0)');
      c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill();
      c.fillStyle = 'rgba(255,255,255,.7)'; c.beginPath(); c.ellipse(x - r * .32, y - r * .58, r * .32, r * .13, -.5, 0, 7); c.fill();
      g = c.createRadialGradient(x, y, r * .82, x, y, r); g.addColorStop(0, 'rgba(255,255,255,0)'); g.addColorStop(1, st === 'alien' ? rgba(col, .55) : 'rgba(255,255,255,.75)'); c.fillStyle = g; c.beginPath(); c.arc(x, y, r, 0, 7); c.fill();
      c.strokeStyle = st === 'alien' ? rgba(col, .9) : 'rgba(255,255,255,.95)'; c.lineWidth = 1.2; c.beginPath(); c.arc(x, y, r, 0, 7); c.stroke();
      // bottom refraction glow
      c.save(); c.globalCompositeOperation = 'lighter'; c.fillStyle = rgba(col, .35); c.beginPath(); c.ellipse(x, y + r * .78, r * .45, r * .12, 0, 0, 7); c.fill(); c.restore();
    } else { c.strokeStyle = rgba(col, .9); c.lineWidth = 2; c.beginPath(); c.arc(x, y, r, 0, 7); c.stroke(); }
    if (o.label) label(c, o.label, x, y + r + (o.ticks ? 30 : 20), o.labelCol || '#0b3a5e', 11, 'center', '700');
    if (o.value) label(c, o.value, x, y + r + (o.ticks ? 44 : 34), o.valueCol || '#0b5aa6', 10, 'center');
  }
  return { orb, genome, xypad, keys, PAL, HUES, rng, setup, rgba, mix, bubble, floaters, caustics, wellBg, label, vein, knob, pond, space, wave, spectrum, pitch, springPlot, springCurve, tube };
})();
