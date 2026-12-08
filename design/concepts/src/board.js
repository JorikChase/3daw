// R14 concept-board renderer. Canvas 2D only, no external assets, no animation (D36):
// every canvas is a still frame of live data. window.DIRECTION holds the direction's tokens.
// Built into each design/concepts/R14-*.html by design/concepts/src/build.py.
(function () {
  "use strict";
  let D = window.DIRECTION;
  let theme = "dark";
  const P = () => D.themes[theme];
  const TOOL = (id) => D.tools[id][theme] || D.tools[id].dark;

  // ---------- colour helpers ----------
  function rgb(hex) {
    const h = hex.replace("#", "");
    return [parseInt(h.slice(0, 2), 16), parseInt(h.slice(2, 4), 16), parseInt(h.slice(4, 6), 16)];
  }
  function A(hex, a) { const [r, g, b] = rgb(hex); return `rgba(${r},${g},${b},${a})`; }
  function mix(h1, h2, t) {
    const a = rgb(h1), b = rgb(h2);
    const c = a.map((v, i) => Math.round(v + (b[i] - v) * t));
    return "#" + c.map((v) => v.toString(16).padStart(2, "0")).join("");
  }
  // Spectrum ramp from design/tokens.json waveform.presets.spectrum (log-Hz axis).
  const RAMP = [[30, "#ff3b3b"], [120, "#ff8a2a"], [400, "#ffd23a"], [1200, "#5fe06a"], [3500, "#3cc8ff"], [9000, "#8a7bff"], [16000, "#e07bff"]];
  function rampHz(f) {
    if (f <= RAMP[0][0]) return RAMP[0][1];
    for (let i = 1; i < RAMP.length; i++) {
      if (f <= RAMP[i][0]) {
        const t = Math.log(f / RAMP[i - 1][0]) / Math.log(RAMP[i][0] / RAMP[i - 1][0]);
        return mix(RAMP[i - 1][1], RAMP[i][1], t);
      }
    }
    return RAMP[RAMP.length - 1][1];
  }
  // 12 pitch classes, a hue wheel walked by fifths so neighbouring semitones differ strongly.
  const PC = ["#ff5a5a", "#5ad1ff", "#ffb03a", "#9a7bff", "#c8f04a", "#ff6fc8", "#3ae0b0", "#ff8a3a", "#6f8cff", "#f5e04a", "#d07bff", "#4ae06a"];

  // ---------- canvas setup ----------
  function setup(cv) {
    const dpr = window.devicePixelRatio || 1;
    const w = +cv.dataset.w, h = +cv.dataset.h;
    cv.width = w * dpr; cv.height = h * dpr;
    cv.style.width = w + "px"; cv.style.height = h + "px";
    const g = cv.getContext("2d");
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.clearRect(0, 0, w, h);
    return { g, w, h };
  }
  const F_UI = "Inter, 'SF Pro Text', system-ui, sans-serif";
  const F_NUM = "'JetBrains Mono', 'SF Mono', ui-monospace, monospace";
  function font(g, size, weight, mono) { g.font = `${weight || 400} ${size}px ${mono ? F_NUM : F_UI}`; }
  function txt(g, s, x, y, col, size, opt) {
    opt = opt || {};
    font(g, size, opt.w, opt.mono || D.style.monoAll);
    g.fillStyle = col; g.textAlign = opt.align || "left"; g.textBaseline = opt.base || "alphabetic";
    if (opt.track) { g.letterSpacing = opt.track + "px"; }
    g.fillText(opt.upper ? s.toUpperCase() : s, x, y);
    g.letterSpacing = "0px";
  }
  // Corner geometry comes from the theme (D59): round | square | chamfer | notch.
  function rr(g, x, y, w, h, r) {
    const c = D.style.corner || "round"; g.beginPath();
    if (c === "square" || r <= 0) { g.rect(x, y, w, h); return; }
    const k = Math.min(r, w / 2, h / 2);
    if (c === "chamfer") { g.moveTo(x + k, y); g.lineTo(x + w - k, y); g.lineTo(x + w, y + k); g.lineTo(x + w, y + h - k); g.lineTo(x + w - k, y + h); g.lineTo(x + k, y + h); g.lineTo(x, y + h - k); g.lineTo(x, y + k); g.closePath(); }
    else if (c === "notch") { g.moveTo(x + k, y); g.lineTo(x + w, y); g.lineTo(x + w, y + h - k); g.lineTo(x + w - k, y + h); g.lineTo(x, y + h); g.lineTo(x, y + k); g.closePath(); }
    else g.roundRect(x, y, w, h, r);
  }
  // A display well: fill (flat or gradient material), optional hairline.
  function well(g, x, y, w, h) {
    const p = P(), s = D.style; rr(g, x, y, w, h, s.ctlRadius);
    if (s.wellGrad) { const gr = g.createLinearGradient(0, y, 0, y + h); gr.addColorStop(0, s.wellGrad[0]); gr.addColorStop(1, s.wellGrad[1]); g.fillStyle = gr; } else g.fillStyle = p.display;
    g.fill();
    if (s.displayStroke) { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, s.ctlRadius); g.strokeStyle = p.line; g.lineWidth = 1; g.stroke(); }
  }
  function material(g, x, y, w, h, r) {
    const s = D.style, p = P(); if (!s.material) return;
    g.save(); rr(g, x, y, w, h, r); g.clip();
    if (s.material === "scan") { g.fillStyle = A(p.text, 0.028); for (let yy = y; yy < y + h; yy += 3) g.fillRect(x, yy, w, 1); }
    if (s.material === "dots") { g.fillStyle = A(p.text, 0.06); for (let yy = y + 4; yy < y + h; yy += 8) for (let xx = x + 4; xx < x + w; xx += 8) g.fillRect(xx, yy, 1, 1); }
    g.restore();
  }
  function frame(g, x, y, w, h, col) {
    const s = D.style, p = P(); if (!s.frame) return;
    if (s.frame === "brackets") { const L = 9, o = 2; g.strokeStyle = col; g.lineWidth = 1.5; g.beginPath();
      [[x + o, y + o, 1, 1], [x + w - o, y + o, -1, 1], [x + o, y + h - o, 1, -1], [x + w - o, y + h - o, -1, -1]].forEach(([cx, cy, dx, dy]) => { g.moveTo(cx + dx * L, cy); g.lineTo(cx, cy); g.lineTo(cx, cy + dy * L); });
      g.stroke();
      g.fillStyle = A(p.text, 0.25); for (let xx = x + 24; xx < x + w - 24; xx += 6) g.fillRect(Math.round(xx), y + h - 4, 1, (Math.round((xx - x) / 6) % 5) ? 2 : 3); }
  }
  function line(g, pts) { g.beginPath(); pts.forEach((p, i) => (i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1]))); }
  function glowStroke(g, pts, col, width, glow) {
    if (glow && D.style.glow) {
      g.save(); g.globalCompositeOperation = theme === "dark" ? "lighter" : "source-over";
      g.shadowColor = A(col, theme === "dark" ? 0.9 : 0.35); g.shadowBlur = glow * (D.style.glowScale || 1);
      line(g, pts); g.strokeStyle = A(col, 0.55); g.lineWidth = width + 1; g.stroke(); g.restore();
    }
    line(g, pts); g.strokeStyle = col; g.lineWidth = width; g.lineJoin = "round"; g.lineCap = "round"; g.stroke();
  }
  // deterministic noise
  let seed = 7;
  function rnd() { seed = (seed * 16807) % 2147483647; return seed / 2147483647; }
  function reseed(s) { seed = s; }

  // ---------- frequency maths ----------
  const FS = 48000, FMIN = 20, FMAX = 20000;
  const fx = (f, x0, w) => x0 + (Math.log(f / FMIN) / Math.log(FMAX / FMIN)) * w;
  const xf = (x, x0, w) => FMIN * Math.pow(FMAX / FMIN, (x - x0) / w);
  function biquad(b) {
    const A_ = Math.pow(10, (b.g || 0) / 40), w0 = (2 * Math.PI * b.f) / FS, cs = Math.cos(w0), sn = Math.sin(w0), al = sn / (2 * (b.q || 0.707));
    let c;
    if (b.t === "pk") c = [1 + al * A_, -2 * cs, 1 - al * A_, 1 + al / A_, -2 * cs, 1 - al / A_];
    else if (b.t === "hp") c = [(1 + cs) / 2, -(1 + cs), (1 + cs) / 2, 1 + al, -2 * cs, 1 - al];
    else if (b.t === "lp") c = [(1 - cs) / 2, 1 - cs, (1 - cs) / 2, 1 + al, -2 * cs, 1 - al];
    else {
      const sq = 2 * Math.sqrt(A_) * al;
      if (b.t === "ls") c = [A_ * (A_ + 1 - (A_ - 1) * cs + sq), 2 * A_ * (A_ - 1 - (A_ + 1) * cs), A_ * (A_ + 1 - (A_ - 1) * cs - sq), A_ + 1 + (A_ - 1) * cs + sq, -2 * (A_ - 1 + (A_ + 1) * cs), A_ + 1 + (A_ - 1) * cs - sq];
      else c = [A_ * (A_ + 1 + (A_ - 1) * cs + sq), -2 * A_ * (A_ - 1 + (A_ + 1) * cs), A_ * (A_ + 1 + (A_ - 1) * cs - sq), A_ + 1 - (A_ - 1) * cs + sq, 2 * (A_ - 1 - (A_ + 1) * cs), A_ + 1 - (A_ - 1) * cs - sq];
    }
    return c;
  }
  function magDb(c, f) {
    const w = (2 * Math.PI * f) / FS, c1 = Math.cos(w), s1 = Math.sin(w), c2 = Math.cos(2 * w), s2 = Math.sin(2 * w);
    const nr = c[0] + c[1] * c1 + c[2] * c2, ni = -(c[1] * s1 + c[2] * s2);
    const dr = c[3] + c[4] * c1 + c[5] * c2, di = -(c[4] * s1 + c[5] * s2);
    return 10 * Math.log10((nr * nr + ni * ni) / (dr * dr + di * di));
  }
  const BANDS = [
    { t: "hp", f: 38, q: 0.8, n: 1 },
    { t: "ls", f: 105, g: 3.5, q: 0.7, n: 2 },
    { t: "pk", f: 380, g: -4.5, q: 1.4, n: 3, sel: true },
    { t: "pk", f: 2400, g: 3, q: 0.9, n: 4 },
    { t: "pk", f: 6300, g: -5.5, q: 5, n: 5, dyn: true },
    { t: "hs", f: 11000, g: 2.5, q: 0.7, n: 6 },
  ];
  BANDS.forEach((b) => (b.c = biquad(b)));
  const eqDb = (f) => BANDS.reduce((s, b) => s + magDb(b.c, f), 0);
  // a mix-bus-ish spectrum (dBFS), deterministic
  const SPEC = (() => { reseed(11); const a = []; for (let i = 0; i < 400; i++) { const f = xf(i, 0, 399); let d = -24 - 3.2 * Math.log2(Math.max(f, 40) / 100) + (rnd() - 0.5) * 5; d += 7 * Math.exp(-Math.pow(Math.log2(f / 62), 2) * 3) + 4 * Math.exp(-Math.pow(Math.log2(f / 220), 2) * 2) + 3 * Math.exp(-Math.pow(Math.log2(f / 3000), 2) * 1.5); if (f < 30) d -= (30 - f) * 1.5; a.push([f, d]); } for (let k = 0; k < 2; k++) for (let i = 1; i < a.length - 1; i++) a[i][1] = (a[i - 1][1] + a[i][1] * 2 + a[i + 1][1]) / 4; return a; })();

  // ---------- shared chrome ----------
  function panel(g, x, y, w, h, toolId, title, sub) {
    const p = P(), t = TOOL(toolId), s = D.style;
    rr(g, x, y, w, h, s.panelRadius); g.fillStyle = p.devBody; g.fill();
    material(g, x, y, w, h, s.panelRadius);
    if (s.panelStroke) { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, s.panelRadius); g.strokeStyle = p.line; g.lineWidth = 1; g.stroke(); }
    frame(g, x, y, w, h, A(t.a, 0.85));
    if (s.header === "raw") {
      g.fillStyle = p.line; g.fillRect(x + 1, y + 22, w - 2, 1);
      glyph(g, toolId, x + 8, y + 5, 11, t.a);
      txt(g, title, x + 25, y + 15, p.text, w < 160 ? 9 : 10, { w: 600, upper: true, track: w < 160 ? 0.3 : 1 });
      if (sub) txt(g, sub, x + w - 22, y + 15, p.text3, 9, { align: "right", upper: true, track: 0.5 });
      g.fillStyle = t.a; g.fillRect(x + w - 14, y + 8, 6, 6); return;
    }
    if (s.header === "code") {
      g.save(); rr(g, x, y, w, h, s.panelRadius); g.clip();
      g.fillStyle = p.devHeader; g.fillRect(x, y, w, 22);
      g.beginPath(); g.moveTo(x, y); g.lineTo(x + 30, y); g.lineTo(x + 22, y + 22); g.lineTo(x, y + 22); g.closePath(); g.fillStyle = t.a; g.fill();
      g.restore();
      glyph(g, toolId, x + 6, y + 5, 11, t.onA);
      const code = (D.codes && D.codes[toolId]) || "00";
      const narrow = w < 160;
      if (!narrow) txt(g, code, x + 34, y + 15, A(t.a, 0.9), 9, { w: 600, mono: true });
      txt(g, title, x + (narrow ? 32 : 52), y + 15, p.text, narrow ? 9 : 10, { w: 600, upper: true, track: narrow ? 0.3 : 1.2 });
      if (sub) txt(g, sub, x + w - 24, y + 15, p.text3, 9, { align: "right", upper: true, track: 0.6 });
      g.fillStyle = A(t.a, 0.5); for (let xx = x + 34; xx < x + w - 10; xx += 4) g.fillRect(xx, y + 21, 2, 1);
      g.beginPath(); g.arc(x + w - 12, y + 11, 3.5, 0, 7); g.fillStyle = t.a; g.fill();
      if (s.glow && theme === "dark") { g.save(); g.globalCompositeOperation = "lighter"; g.shadowColor = t.a; g.shadowBlur = 8; g.fill(); g.restore(); }
      return;
    }
    if (s.header === "block") {
      g.save(); rr(g, x, y, w, h, s.panelRadius); g.clip();
      g.fillStyle = t.a; g.fillRect(x, y, w, 22); g.restore();
      glyph(g, toolId, x + 8, y + 5, 12, t.onA);
      txt(g, title, x + 26, y + 15, t.onA, 11, { w: 650, upper: true, track: 0.6 });
      if (sub) txt(g, sub, x + w - 8, y + 15, A(t.onA, 0.8), 10, { align: "right", w: 500 });
    } else {
      g.fillStyle = p.devHeader; g.save(); rr(g, x, y, w, h, s.panelRadius); g.clip(); g.fillRect(x, y, w, 22);
      if (s.header === "prism") { const gr = g.createLinearGradient(x, 0, x + w, 0); RAMP.forEach(([f, c], i) => gr.addColorStop(i / (RAMP.length - 1), c)); g.fillStyle = gr; g.globalAlpha = 0.9; g.fillRect(x, y + 21, w, 1.5); g.globalAlpha = 1; }
      if (s.header === "dot") { g.fillStyle = t.a; g.fillRect(x, y, 3, 22); }
      g.restore();
      glyph(g, toolId, x + 10, y + 5, 12, s.header === "prism" ? p.text : t.a);
      txt(g, title, x + 28, y + 15, p.text, 11, { w: 500 });
      if (sub) txt(g, sub, x + w - 10, y + 15, p.text2, 10, { align: "right" });
    }
    // power toggle
    const px = x + w - (sub ? 10 + g.measureText(sub).width + 18 : 20);
    g.beginPath(); g.arc(px, y + 11, 4, 0, Math.PI * 2); g.fillStyle = s.header === "block" ? t.onA : t.a; g.fill();
  }
  // tool glyphs on a 12-unit grid, same stroke for every tool: the family ident.
  function glyph(g, id, x, y, s, col) {
    g.save(); g.translate(x, y); g.scale(s / 12, s / 12); g.strokeStyle = col; g.fillStyle = col; g.lineWidth = 1.6; g.lineCap = "round"; g.lineJoin = "round";
    g.beginPath();
    switch (id) {
      case "eq": g.moveTo(0, 8); g.bezierCurveTo(3, 8, 4, 1, 6, 1); g.bezierCurveTo(8, 1, 9, 8, 12, 8); break;
      case "comp": g.moveTo(0, 11); g.lineTo(6, 5); g.lineTo(12, 3); g.moveTo(6, 0); g.lineTo(6, 12); break;
      case "limit": g.moveTo(0, 11); g.lineTo(7, 3); g.lineTo(12, 3); g.moveTo(0, 1.5); g.lineTo(12, 1.5); break;
      case "multi": g.moveTo(0, 10); g.lineTo(3, 10); g.moveTo(4.5, 6); g.lineTo(7.5, 6); g.moveTo(9, 2); g.lineTo(12, 2); g.moveTo(0, 12); g.lineTo(12, 12); break;
      case "delay": g.stroke(); [[1.5, 6, 1.8], [6, 6, 1.4], [10.2, 6, 1]].forEach(([cx, cy, r]) => { g.beginPath(); g.arc(cx, cy, r, 0, 7); g.fill(); }); g.beginPath(); break;
      case "sat": for (let i = 0; i <= 12; i++) { const v = 6 - 5 * Math.tanh((i - 6) / 2.2); i ? g.lineTo(i, v) : g.moveTo(i, v); } break;
      case "tune": g.moveTo(0, 9); g.lineTo(3, 9); g.lineTo(3, 6); g.lineTo(7, 6); g.lineTo(7, 3); g.lineTo(12, 3); break;
      case "shaper": g.moveTo(0, 11); g.lineTo(4, 2); g.lineTo(4, 11); g.lineTo(8, 2); g.lineTo(8, 11); g.lineTo(12, 2); break;
      case "good": g.moveTo(6, 0); g.lineTo(7.2, 4.8); g.lineTo(12, 6); g.lineTo(7.2, 7.2); g.lineTo(6, 12); g.lineTo(4.8, 7.2); g.lineTo(0, 6); g.lineTo(4.8, 4.8); g.closePath(); g.fill(); break;
    }
    g.stroke(); g.restore();
  }

  // ---------- controls ----------
  // st: {hover, pressed, focus, mod, disabled, bipolar}
  function knob(g, cx, cy, r, v, toolId, label, value, st) {
    st = st || {}; const p = P(), t = TOOL(toolId), s = D.style;
    const a0 = Math.PI * 0.75, a1 = Math.PI * 2.25, av = a0 + (a1 - a0) * v, amid = (a0 + a1) / 2;
    const col = st.disabled ? p.text3 : t.a;
    g.save(); if (st.disabled) g.globalAlpha = 0.45;
    if (s.knob === "ring") {
      if (s.knobTicks) { for (let k = 0; k <= 20; k++) { const a = a0 + (a1 - a0) * (k / 20), on = a <= av + 1e-6, r1 = r + 3, r2 = r + (k % 5 ? 5 : 7);
        g.beginPath(); g.moveTo(cx + Math.cos(a) * r1, cy + Math.sin(a) * r1); g.lineTo(cx + Math.cos(a) * r2, cy + Math.sin(a) * r2); g.strokeStyle = on && !st.bipolar ? A(col, 0.9) : A(p.text, 0.22); g.lineWidth = 1; g.stroke(); } }
      g.beginPath(); g.arc(cx, cy, r, a0, a1); g.strokeStyle = p.track; g.lineWidth = 2.5; g.lineCap = "round"; g.stroke();
      const from = st.bipolar ? amid : a0;
      g.save(); if (s.glow && !st.disabled && theme === "dark") { g.shadowColor = A(col, 0.8); g.shadowBlur = 6; }
      g.beginPath(); g.arc(cx, cy, r, Math.min(from, av), Math.max(from, av)); g.strokeStyle = col; g.lineWidth = 2.5; g.stroke(); g.restore();
      g.beginPath(); g.arc(cx, cy, r - 5, 0, 7); g.fillStyle = st.pressed ? p.ctlPressed : st.hover ? p.ctlHover : p.ctl; g.fill();
      g.beginPath(); g.moveTo(cx + Math.cos(av) * (r - 12), cy + Math.sin(av) * (r - 12)); g.lineTo(cx + Math.cos(av) * (r - 6), cy + Math.sin(av) * (r - 6)); g.strokeStyle = p.text; g.lineWidth = 2; g.stroke();
      if (st.mod) { g.beginPath(); g.arc(cx, cy, r + 4, av, Math.min(a1, av + (a1 - a0) * st.mod)); g.strokeStyle = p.mod; g.lineWidth = 1.5; g.stroke(); g.beginPath(); g.arc(cx + Math.cos(av + (a1 - a0) * st.mod * 0.6) * (r + 4), cy + Math.sin(av + (a1 - a0) * st.mod * 0.6) * (r + 4), 2, 0, 7); g.fillStyle = p.mod; g.fill(); }
    } else if (s.knob === "wedge") {
      g.beginPath(); g.arc(cx, cy, r, 0, 7); g.fillStyle = st.pressed ? p.ctlPressed : st.hover ? p.ctlHover : p.ctl; g.fill();
      const from = st.bipolar ? amid : a0;
      g.beginPath(); g.moveTo(cx, cy); g.arc(cx, cy, r, Math.min(from, av), Math.max(from, av)); g.closePath(); g.fillStyle = col; g.fill();
      g.beginPath(); g.arc(cx, cy, r * 0.42, 0, 7); g.fillStyle = p.devBody; g.fill();
      if (st.mod) { g.beginPath(); g.arc(cx, cy, r + 3, av, Math.min(a1, av + (a1 - a0) * st.mod)); g.strokeStyle = t.b; g.lineWidth = 3; g.lineCap = "butt"; g.stroke(); }
    } else { // "disc": macro-style knob for the bar direction
      g.beginPath(); g.arc(cx, cy, r, 0, 7); g.fillStyle = st.pressed ? p.ctlPressed : st.hover ? p.ctlHover : p.ctl; g.fill();
      g.beginPath(); g.arc(cx, cy, r - 2, a0, a1); g.strokeStyle = p.track; g.lineWidth = 3; g.stroke();
      const from = st.bipolar ? amid : a0; g.beginPath(); g.arc(cx, cy, r - 2, Math.min(from, av), Math.max(from, av));
      g.strokeStyle = st.color || col; g.lineWidth = 3; g.stroke();
      if (st.mod) { g.beginPath(); g.arc(cx, cy, r + 3, av, Math.min(a1, av + (a1 - a0) * st.mod)); g.strokeStyle = p.mod; g.lineWidth = 1.5; g.stroke(); }
    }
    g.restore();
    if (st.focus) { g.beginPath(); g.arc(cx, cy, r + (st.mod ? 8 : 4), 0, 7); g.strokeStyle = p.focus; g.lineWidth = 2; g.stroke(); }
    if (label) txt(g, label, cx, cy + r + (s.knob === "wedge" ? 14 : 13), p.text2, s.labelSize, { align: "center", upper: s.labelUpper, track: s.labelUpper ? 0.5 : 0, w: s.labelUpper ? 600 : 400 });
    if (value) txt(g, value, cx, cy + r + (s.knob === "wedge" ? 28 : 25), st.disabled ? p.text3 : p.text, s.valueSize, { align: "center", mono: s.valueMono, w: s.valueWeight });
  }
  function bar(g, x, y, w, h, v, toolId, label, value, st) {
    st = st || {}; const p = P(), t = TOOL(toolId), s = D.style;
    const col = st.color || (st.disabled ? p.text3 : t.a);
    g.save(); if (st.disabled) g.globalAlpha = 0.45;
    rr(g, x, y, w, h, s.ctlRadius); g.fillStyle = p.inset; g.fill();
    g.save(); rr(g, x, y, w, h, s.ctlRadius); g.clip();
    if (s.barStyle === "outline") {
      const m = st.bipolar ? x + w / 2 : x, e = x + w * v;
      g.fillStyle = A(col, 0.2); g.fillRect(Math.min(m, e), y, Math.abs(e - m), h);
      g.fillStyle = col; g.fillRect(Math.round(e) - 1, y, 2, h);
      for (let k = 1; k < 10; k++) { g.fillStyle = A(p.text, 0.18); g.fillRect(Math.round(x + (w * k) / 10), y + h - (k % 5 ? 3 : 5), 1, k % 5 ? 3 : 5); }
    } else if (st.bipolar) { const m = x + w / 2, e = x + w * v; g.fillStyle = A(col, 0.85); g.fillRect(Math.min(m, e), y, Math.abs(e - m), h); }
    else if (st.gradient) { const gr = g.createLinearGradient(x, 0, x + w, 0); st.gradient.forEach(([o, c]) => gr.addColorStop(o, c)); g.fillStyle = gr; g.globalAlpha = 0.9; g.fillRect(x, y, w * v, h); g.globalAlpha = 1; }
    else { g.fillStyle = A(col, 0.85); g.fillRect(x, y, w * v, h); }
    if (st.mod) { g.fillStyle = A(p.mod, 0.9); g.fillRect(x + w * v, y + h - 3, w * st.mod, 3); }
    if (st.hover) { g.fillStyle = p.hoverOverlay; g.fillRect(x, y, w, h); }
    if (st.pressed) { g.fillStyle = p.pressedOverlay; g.fillRect(x, y, w, h); }
    g.restore();
    const onL = st.onFill && w * v > 44 ? st.onFill : p.text, onV = st.onFill && v > 0.85 ? st.onFill : p.text;
    if (s.barStyle === "outline") { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, s.ctlRadius); g.strokeStyle = p.line; g.lineWidth = 1; g.stroke(); }
    if (label) txt(g, label, x + 6, y + h / 2 + 4, onL, s.labelSize + 1, { w: 500 });
    if (value) txt(g, value, x + w - 6, y + h / 2 + 4, onV, s.valueSize, { align: "right", mono: s.valueMono, w: s.valueWeight });
    g.restore();
    if (st.focus) { rr(g, x - 3, y - 3, w + 6, h + 6, s.ctlRadius + 2); g.strokeStyle = p.focus; g.lineWidth = 2; g.stroke(); }
  }
  function chip(g, x, y, w, h, label, on, toolId, st) {
    st = st || {}; const p = P(), t = TOOL(toolId), s = D.style;
    rr(g, x, y, w, h, s.ctlRadius); g.fillStyle = on ? (s.chipOn === "fill" ? t.a : A(t.a, 0.22)) : p.ctl; g.fill();
    if (on && s.chipOn === "outline") { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, s.ctlRadius); g.strokeStyle = t.a; g.lineWidth = 1; g.stroke(); }
    if (st.hover) { rr(g, x, y, w, h, s.ctlRadius); g.fillStyle = p.hoverOverlay; g.fill(); }
    txt(g, label, x + w / 2, y + h / 2 + 4, on ? (s.chipOn === "fill" ? t.onA : p.text) : p.text2, 10, { align: "center", w: on ? 600 : 400, upper: s.labelUpper, track: s.labelUpper ? 0.4 : 0 });
    if (st.focus) { rr(g, x - 3, y - 3, w + 6, h + 6, s.ctlRadius + 2); g.strokeStyle = p.focus; g.lineWidth = 2; g.stroke(); }
  }
  function segmented(g, x, y, w, h, items, sel, toolId) {
    const p = P(), s = D.style, cw = w / items.length;
    rr(g, x, y, w, h, s.ctlRadius); g.fillStyle = p.ctl; g.fill();
    items.forEach((it, i) => { if (i === sel) { rr(g, x + i * cw + 1, y + 1, cw - 2, h - 2, Math.max(0, s.ctlRadius - 1)); g.fillStyle = s.chipOn === "fill" ? TOOL(toolId).a : A(TOOL(toolId).a, 0.25); g.fill(); }
      txt(g, it, x + i * cw + cw / 2, y + h / 2 + 4, i === sel ? (s.chipOn === "fill" ? TOOL(toolId).onA : p.text) : p.text2, 10, { align: "center", w: i === sel ? 600 : 400 }); });
  }
  function readout(g, x, y, label, value, unit, toolId, align) {
    const p = P(), s = D.style; align = align || "left";
    txt(g, label, x, y, p.text2, s.labelSize, { upper: s.labelUpper, track: s.labelUpper ? 0.5 : 0, w: s.labelUpper ? 600 : 400, align });
    font(g, s.readoutSize, s.readoutWeight, s.valueMono);
    txt(g, value, x, y + s.readoutSize + 4, s.readoutTool ? TOOL(toolId).a : p.text, s.readoutSize, { mono: s.valueMono, w: s.readoutWeight, align });
    if (unit) { const vw = g.measureText(value).width; txt(g, unit, align === "left" ? x + vw + 3 : x + 3, y + s.readoutSize + 4, p.text2, 10, { align: "left" }); }
  }
  function meterV(g, x, y, w, h, v, peak, toolId, gr) {
    const p = P();
    g.fillStyle = p.inset; g.fillRect(x, y, w, h);
    if (D.style.meterLed) {
      const n = Math.floor(h / 4);
      for (let i = 0; i < n; i++) { const yy = gr ? y + i * 4 : y + h - (i + 1) * 4, f = (i + 0.5) / n, on = f <= v;
        let c = gr ? TOOL(toolId).a : f > 0.9 ? "#ff4b4b" : f > 0.75 ? "#f5c542" : TOOL(toolId).a;
        g.fillStyle = on ? c : A(p.text, 0.06); g.fillRect(x, yy, w, 3); }
      return;
    }
    if (gr) { g.fillStyle = TOOL(toolId).a; g.fillRect(x, y, w, h * v); return; }
    const gr2 = g.createLinearGradient(0, y + h, 0, y); D.meter.forEach(([o, c]) => gr2.addColorStop(o, c));
    g.fillStyle = gr2; g.fillRect(x, y + h * (1 - v), w, h * v);
    g.fillStyle = p.text; g.fillRect(x, y + h * (1 - peak), w, 1);
  }

  // ---------- grids ----------
  function freqGrid(g, x, y, w, h, dbRange) {
    const p = P();
    g.save(); g.strokeStyle = p.grid; g.lineWidth = 1;
    [50, 100, 200, 500, 1000, 2000, 5000, 10000].forEach((f) => { const gx = Math.round(fx(f, x, w)) + 0.5; g.beginPath(); g.moveTo(gx, y); g.lineTo(gx, y + h); g.stroke(); });
    for (let d = -dbRange; d <= dbRange; d += dbRange / 3) { const gy = Math.round(y + h / 2 - (d / dbRange) * (h / 2)) + 0.5; g.strokeStyle = d === 0 ? p.gridStrong : p.grid; g.beginPath(); g.moveTo(x, gy); g.lineTo(x + w, gy); g.stroke(); }
    g.restore();
    [[50, "50"], [100, "100"], [200, "200"], [500, "500"], [1000, "1k"], [2000, "2k"], [5000, "5k"], [10000, "10k"]].forEach(([f, s]) => txt(g, s, fx(f, x, w) + 3, y + h - 4, p.text3, 9, { mono: true }));
  }

  // ---------- EQ ----------
  function drawEQ(cv) {
    const { g, w, h } = setup(cv), p = P(), t = TOOL("eq"), s = D.style;
    panel(g, 0, 0, w, h, "eq", "EQ", "8 bands · zero latency");
    const gx = 12, gy = 30, gw = w - 24, gh = h - 30 - 74, R = 18;
    well(g, gx, gy, gw, gh);
    g.save(); rr(g, gx, gy, gw, gh, s.ctlRadius); g.clip();
    freqGrid(g, gx, gy, gw, gh, R);
    const dbY = (d) => gy + gh / 2 - (d / R) * (gh / 2);
    const specY = (d) => gy + gh - ((d + 90) / 90) * gh;
    // analyzer
    if (s.analyzer === "columns") {
      const n = 96;
      for (let i = 0; i < n; i++) { const x0 = gx + (i / n) * gw, f = xf(x0 + gw / n / 2, gx, gw), si = Math.min(399, Math.max(0, Math.round(((x0 - gx) / gw) * 399))); const d = SPEC[si][1] + eqDb(f); const yy = specY(d); const c = rampHz(f);
        const gr = g.createLinearGradient(0, yy, 0, gy + gh); gr.addColorStop(0, A(c, theme === "dark" ? 0.55 : 0.6)); gr.addColorStop(1, A(c, 0.04)); g.fillStyle = gr; g.fillRect(x0 + 0.5, yy, gw / n - 1.5, gy + gh - yy);
        g.fillStyle = A(c, 0.95); g.fillRect(x0 + 0.5, yy, gw / n - 1.5, 1.5); }
    } else {
      const pts = SPEC.map(([f, d], i) => [gx + (i / 399) * gw, specY(d + eqDb(f))]);
      if (s.analyzer === "steps") {
        g.beginPath(); g.moveTo(gx, gy + gh); const n = 60; for (let i = 0; i < n; i++) { const si = Math.round((i / n) * 399), y2 = pts[si][1]; g.lineTo(gx + (i / n) * gw, y2); g.lineTo(gx + ((i + 1) / n) * gw, y2); } g.lineTo(gx + gw, gy + gh); g.closePath();
        g.fillStyle = A(p.text, theme === "dark" ? 0.10 : 0.08); g.fill();
      } else {
        // pre-EQ ghost + post-EQ fill
        line(g, SPEC.map(([f, d], i) => [gx + (i / 399) * gw, specY(d)])); g.strokeStyle = A(p.text, 0.18); g.lineWidth = 1; g.stroke();
        g.beginPath(); pts.forEach((pt, i) => (i ? g.lineTo(pt[0], pt[1]) : g.moveTo(pt[0], pt[1]))); g.lineTo(gx + gw, gy + gh); g.lineTo(gx, gy + gh); g.closePath();
        const gr = g.createLinearGradient(0, gy, 0, gy + gh); gr.addColorStop(0, A(t.a, 0.30)); gr.addColorStop(1, A(t.a, 0.02)); g.fillStyle = gr; g.fill();
        line(g, pts); g.strokeStyle = A(t.a, 0.55); g.lineWidth = 1; g.stroke();
      }
    }
    // per-band contributions
    BANDS.forEach((b) => {
      if (b.t === "hp") return;
      const col = s.bandColor === "freq" ? rampHz(b.f) : s.bandColor === "sign" ? ((b.g || 0) >= 0 ? t.a : t.b) : t.a;
      const pts = []; for (let x = 0; x <= gw; x += 2) pts.push([gx + x, dbY(magDb(b.c, xf(gx + x, gx, gw)))]);
      g.beginPath(); g.moveTo(gx, dbY(0)); pts.forEach((pt) => g.lineTo(pt[0], pt[1])); g.lineTo(gx + gw, dbY(0)); g.closePath();
      if (s.bandFill === "ink") { g.save(); g.globalCompositeOperation = theme === "dark" ? "screen" : "multiply"; g.fillStyle = A(col, b.sel ? 0.75 : 0.5); g.fill(); g.restore(); }
      else { g.fillStyle = A(col, b.sel ? 0.28 : 0.10); g.fill(); }
    });
    // total curve
    const tot = []; for (let x = 0; x <= gw; x += 1) tot.push([gx + x, dbY(eqDb(xf(gx + x, gx, gw)))]);
    if (s.bandColor === "freq") { // curve coloured along x by frequency
      for (let i = 1; i < tot.length; i += 3) { const seg = tot.slice(i - 1, i + 3); glowStroke(g, seg, rampHz(xf(tot[i][0], gx, gw)), 2, 0); }
    } else glowStroke(g, tot, s.curveCol === "text" ? p.text : t.a, s.curveWidth, 10);
    // dynamic band: range shown as a second, thinner curve
    const db = BANDS[4]; const dynC = biquad({ ...db, g: db.g + 3.5 }); const dyn = [];
    for (let x = fx(2500, gx, gw); x <= fx(15000, gx, gw); x += 1) { const f = xf(x, gx, gw); dyn.push([x, dbY(eqDb(f) - magDb(db.c, f) + magDb(dynC, f))]); }
    line(g, dyn); g.setLineDash([3, 3]); g.strokeStyle = A(s.bandColor === "freq" ? rampHz(db.f) : s.bandColor === "sign" ? t.b : t.a, 0.8); g.lineWidth = 1; g.stroke(); g.setLineDash([]);
    // handles
    BANDS.forEach((b) => {
      const hx = fx(b.f, gx, gw), hy = b.t === "hp" ? dbY(0) : dbY(b.g || 0);
      const col = s.bandColor === "freq" ? rampHz(b.f) : s.bandColor === "sign" ? ((b.g || 0) >= 0 ? t.a : t.b) : t.a;
      const r = b.sel ? 9 : 7;
      if (s.handle === "ring") { g.beginPath(); g.arc(hx, hy, r, 0, 7); g.fillStyle = b.sel ? col : p.display; g.fill(); g.strokeStyle = col; g.lineWidth = 1.5; g.stroke(); txt(g, String(b.n), hx, hy + 3.5, b.sel ? t.onA : col, 9, { align: "center", w: 650 }); }
      else if (s.handle === "disc") { g.beginPath(); g.arc(hx, hy, r, 0, 7); g.fillStyle = col; g.fill(); if (b.sel) { g.strokeStyle = p.text; g.lineWidth = 2; g.stroke(); } txt(g, String(b.n), hx, hy + 3.5, "#101012", 9, { align: "center", w: 650 }); }
      else if (s.handle === "diamond") { g.beginPath(); g.moveTo(hx, hy - r - 1); g.lineTo(hx + r + 1, hy); g.lineTo(hx, hy + r + 1); g.lineTo(hx - r - 1, hy); g.closePath(); g.fillStyle = b.sel ? col : p.display; g.fill(); g.strokeStyle = col; g.lineWidth = 1.5; g.stroke(); txt(g, String(b.n), hx, hy + 3.5, b.sel ? t.onA : col, 9, { align: "center", w: 650 }); }
      else { rr(g, hx - r, hy - r, r * 2, r * 2, 2); g.fillStyle = col; g.fill(); if (b.sel) { g.strokeStyle = theme === "dark" ? "#fff" : "#000"; g.lineWidth = 2; g.stroke(); } txt(g, String(b.n), hx, hy + 3.5, s.bandColor === "sign" ? ((b.g || 0) >= 0 ? t.onA : t.onB) : t.onA, 9, { align: "center", w: 700 }); }
      if (b.sel) { // Q whiskers
        const wq = (gw / 10) / b.q; g.strokeStyle = A(col, 0.8); g.lineWidth = 1.5; g.beginPath(); g.moveTo(hx - wq, hy); g.lineTo(hx - r - 3, hy); g.moveTo(hx + r + 3, hy); g.lineTo(hx + wq, hy); g.stroke();
      }
    });
    g.restore();
    // selected-band controls
    const by = gy + gh + 10;
    const sel = BANDS[2], sc = s.bandColor === "freq" ? rampHz(sel.f) : s.bandColor === "sign" ? t.b : t.a;
    txt(g, "Band 3 · Bell", gx, by + 12, p.text, 11, { w: 600 });
    segmented(g, gx, by + 20, 150, 18, ["Bell", "Shelf", "Cut", "Notch"], 0, "eq");
    chip(g, gx, by + 44, 70, 18, "Dynamic", false, "eq"); chip(g, gx + 76, by + 44, 74, 18, "Stereo", true, "eq");
    if (s.knob === "bar") {
      bar(g, gx + 162, by + 4, 160, 18, Math.log(sel.f / 20) / Math.log(1000), "eq", "Freq", "380 Hz", { color: s.bandColor === "freq" ? rampHz(sel.f) : undefined, gradient: s.bandColor === "freq" ? RAMP.map(([f, c], i) => [i / (RAMP.length - 1), c]) : null, onFill: "#101012" });
      bar(g, gx + 162, by + 26, 160, 18, 0.5 - 4.5 / 36, "eq", "Gain", "−4.5 dB", { bipolar: true, color: sc, focus: true });
      bar(g, gx + 162, by + 48, 160, 18, 0.35, "eq", "Q", "1.40", { color: sc, hover: true });
      bar(g, gx + 332, by + 4, 150, 18, 0.5, "eq", "Output", "0.0 dB", { bipolar: true });
      bar(g, gx + 332, by + 26, 150, 18, 1, "eq", "Mix", "100 %", {});
      bar(g, gx + 332, by + 48, 150, 18, 0.6, "eq", "Range", "12 dB", { mod: 0.15 });
      knob(g, w - 50, by + 24, 18, 0.55, "eq", null, null, { color: sc });
      txt(g, "Analyzer", w - 50, by + 58, p.text2, 9, { align: "center" });
    } else {
      const ks = [["Freq", 0.42, "380 Hz"], ["Gain", 0.375, "−4.5 dB", { bipolar: true, focus: true }], ["Q", 0.35, "1.40", { hover: true }], ["Output", 0.5, "0.0 dB", { bipolar: true }], ["Mix", 1, "100 %"], ["Range", 0.6, "12 dB", { mod: 0.15 }]];
      ks.forEach(([l, v, val, st], i) => knob(g, gx + 200 + i * 62, by + 20, 15, v, "eq", l, val, st));
    }
  }

  // ---------- Compressor ----------
  function compData() {
    reseed(3); const N = 220, inp = [], gr = [];
    let env = 0;
    for (let i = 0; i < N; i++) {
      const beat = i % 28, kick = Math.exp(-beat / 5) * 0.9, body = 0.35 + 0.1 * Math.sin(i / 9) + (rnd() - 0.5) * 0.12;
      const lvl = Math.min(1, Math.max(kick, body));
      const db = -40 + lvl * 40, over = Math.max(0, db - -18), target = over * (1 - 1 / 4);
      env = target > env ? env + (target - env) * 0.6 : env + (target - env) * 0.12;
      inp.push(lvl); gr.push(env);
    }
    return { inp, gr };
  }
  function drawComp(cv) {
    const { g, w, h } = setup(cv), p = P(), t = TOOL("comp"), s = D.style;
    panel(g, 0, 0, w, h, "comp", "Compressor", "sidechain: Kick");
    const top = 30, dh = h - top - 12;
    // transfer curve
    const tx = 12, tw = dh - 70, ty = top;
    well(g, tx, ty, tw, tw);
    g.save(); rr(g, tx, ty, tw, tw, s.ctlRadius); g.clip();
    g.strokeStyle = p.grid; g.lineWidth = 1; for (let i = 1; i < 6; i++) { g.beginPath(); g.moveTo(tx + (i * tw) / 6 + 0.5, ty); g.lineTo(tx + (i * tw) / 6 + 0.5, ty + tw); g.moveTo(tx, ty + (i * tw) / 6 + 0.5); g.lineTo(tx + tw, ty + (i * tw) / 6 + 0.5); g.stroke(); }
    line(g, [[tx, ty + tw], [tx + tw, ty]]); g.strokeStyle = p.gridStrong; g.stroke();
    const thr = -18, ratio = 4, knee = 6, map = (d) => { const o = d - thr; if (2 * o < -knee) return d; if (2 * Math.abs(o) <= knee) return d + ((1 / ratio - 1) * Math.pow(o + knee / 2, 2)) / (2 * knee); return thr + o / ratio; };
    const tp = []; for (let i = 0; i <= 60; i++) { const d = -60 + i; tp.push([tx + (i / 60) * tw, ty + tw - ((map(d) + 60) / 60) * tw]); }
    if (s.bandFill === "ink") { g.beginPath(); g.moveTo(tx, ty + tw); tp.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(tx + tw, ty + tw); g.closePath(); g.fillStyle = A(t.a, 0.85); g.fill(); }
    glowStroke(g, tp, s.bandFill === "ink" ? (theme === "dark" ? "#fff" : "#000") : t.a, 2, 8);
    // current level dot
    const cd = -9, cxp = tx + ((cd + 60) / 60) * tw, cyp = ty + tw - ((map(cd) + 60) / 60) * tw;
    g.beginPath(); g.arc(cxp, cyp, 4, 0, 7); g.fillStyle = s.analyzer === "columns" ? "#ff6a3a" : p.text; g.fill();
    g.restore();
    // history
    const hx = tx + tw + 10, hw = w - hx - 12 - 34, hy = top, hh = tw;
    well(g, hx, hy, hw, hh);
    g.save(); rr(g, hx, hy, hw, hh, s.ctlRadius); g.clip();
    const { inp, gr } = compData(), N = inp.length, colw = hw / N;
    const thrY = hy + hh * (18 / 40); g.strokeStyle = A(t.a, 0.6); g.setLineDash([4, 4]); g.beginPath(); g.moveTo(hx, thrY + 0.5); g.lineTo(hx + hw, thrY + 0.5); g.stroke(); g.setLineDash([]);
    for (let i = 0; i < N; i++) {
      const x0 = hx + i * colw, ih = inp[i] * hh, oh = Math.max(0, ih - (gr[i] / 40) * hh);
      if (s.analyzer === "columns") { const heat = Math.min(1, gr[i] / 9); g.fillStyle = A(p.text, 0.12); g.fillRect(x0, hy + hh - ih, colw + 0.3, ih); g.fillStyle = A(mix("#5fe06a", "#ff3b3b", heat), 0.75); g.fillRect(x0, hy + hh - oh, colw + 0.3, oh); }
      else if (s.bandFill === "ink") { g.fillStyle = A(t.b, 0.55); g.fillRect(x0, hy + hh - ih, colw + 0.3, ih); g.save(); g.globalCompositeOperation = theme === "dark" ? "screen" : "multiply"; g.fillStyle = A(t.a, 0.9); g.fillRect(x0, hy + hh - oh, colw + 0.3, oh); g.restore(); }
      else { g.fillStyle = A(p.text, 0.10); g.fillRect(x0, hy + hh - ih, colw + 0.3, ih); g.fillStyle = A(p.text, 0.28); g.fillRect(x0, hy + hh - oh, colw + 0.3, oh); }
    }
    const grp = gr.map((v, i) => [hx + i * colw, hy + (v / 12) * hh * 0.5]);
    if (s.bandFill === "ink") { g.beginPath(); g.moveTo(hx, hy); grp.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(hx + hw, hy); g.closePath(); g.fillStyle = t.b; g.fill(); }
    else if (s.analyzer === "columns") { g.beginPath(); g.moveTo(hx, hy); grp.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(hx + hw, hy); g.closePath(); const gg = g.createLinearGradient(0, hy, 0, hy + hh * 0.5); gg.addColorStop(0, A("#ff3b3b", 0.1)); gg.addColorStop(1, A("#ff8a2a", 0.6)); g.fillStyle = gg; g.fill(); glowStroke(g, grp, "#ffb03a", 1.5, 0); }
    else { g.beginPath(); g.moveTo(hx, hy); grp.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(hx + hw, hy); g.closePath(); g.fillStyle = A(t.a, 0.14); g.fill(); glowStroke(g, grp, t.a, 2, 10); }
    txt(g, "GR", hx + 6, hy + hh - 6, p.text3, 9, { mono: true }); txt(g, "−18 dB", hx + hw - 6, thrY - 4, A(t.a, 0.9), 9, { mono: true, align: "right" });
    g.restore();
    // GR meter
    const mx = w - 12 - 26; meterV(g, mx, top, 10, hh, 0.32, 0, "comp", true); meterV(g, mx + 14, top, 10, hh, 0.72, 0.8, "comp");
    txt(g, "GR", mx + 5, top + hh + 11, p.text3, 9, { align: "center", mono: true }); txt(g, "OUT", mx + 19, top + hh + 11, p.text3, 9, { align: "center", mono: true });
    // controls
    const cy = top + hh + 16;
    if (s.knob === "bar") {
      const items = [["Threshold", 0.55, "−18.0 dB", { focus: true }], ["Ratio", 0.4, "4.0 : 1"], ["Attack", 0.2, "3.0 ms", { hover: true }], ["Release", 0.45, "80 ms", { mod: 0.12 }], ["Knee", 0.3, "6 dB"], ["Makeup", 0.6, "+4.5 dB"]];
      items.forEach(([l, v, val, st], i) => bar(g, tx + (i % 3) * ((w - 24) / 3), cy + Math.floor(i / 3) * 24, (w - 24) / 3 - 8, 18, v, "comp", l, val, st));
    } else {
      const items = [["Threshold", 0.55, "−18.0 dB", { focus: true }], ["Ratio", 0.4, "4.0 : 1"], ["Attack", 0.2, "3.0 ms", { hover: true }], ["Release", 0.45, "80 ms", { mod: 0.12 }], ["Knee", 0.3, "6 dB"], ["Makeup", 0.6, "+4.5 dB"], ["Mix", 1, "100 %"]];
      items.forEach(([l, v, val, st], i) => knob(g, tx + 26 + i * ((w - 150) / 6.5), cy + 18, 14, v, "comp", l, val, st));
      chip(g, w - 104, cy + 4, 92, 18, "SC Kick ▾", true, "comp"); chip(g, w - 104, cy + 26, 92, 18, "SC listen", false, "comp");
    }
  }

  // ---------- Tune ----------
  function tuneData() {
    // a sung phrase (MIDI note numbers), slightly off, with scoops and vibrato
    const notes = [[0, 26, 64], [28, 58, 66], [60, 88, 67], [92, 140, 69], [144, 170, 67], [172, 210, 64]];
    reseed(5); const raw = [], cor = [];
    notes.forEach(([a, b, n], k) => {
      const off = [0.32, -0.28, 0.22, -0.35, 0.27, -0.2][k];
      for (let i = a; i <= b; i++) {
        const u = (i - a) / (b - a), scoop = Math.exp(-u * 9) * -0.9, vib = 0.18 * Math.sin(i * 0.55) * Math.min(1, u * 2.5);
        raw.push([i, n + off + scoop + vib + (rnd() - 0.5) * 0.04]);
        cor.push([i, n + scoop * 0.15 + vib * 0.25]);
      }
      raw.push(null); cor.push(null);
    });
    return { notes, raw, cor };
  }
  function drawTune(cv) {
    const { g, w, h } = setup(cv), p = P(), t = TOOL("tune"), s = D.style;
    panel(g, 0, 0, w, h, "tune", "Tune", "C major · hard");
    const gx = 40, gy = 30, gw = w - gx - 12, gh = h - gy - 70, lo = 61.5, hi = 71.5, ny = (n) => gy + gh - ((n - lo) / (hi - lo)) * gh, T = 210;
    const tx = (i) => gx + (i / T) * gw, rowH = gh / (hi - lo);
    well(g, gx, gy, gw, gh);
    const scale = [0, 2, 4, 5, 7, 9, 11], names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"];
    g.save(); rr(g, gx, gy, gw, gh, s.ctlRadius); g.clip();
    for (let n = Math.ceil(lo); n <= hi; n++) {
      const inS = scale.includes(n % 12), y = ny(n) - rowH / 2;
      if (s.analyzer === "columns") g.fillStyle = inS ? A(PC[(n * 7) % 12], 0.07) : A("#000", theme === "dark" ? 0.18 : 0.04);
      else g.fillStyle = inS ? A(p.text, 0.035) : A("#000", theme === "dark" ? 0.2 : 0.05);
      g.fillRect(gx, y, gw, rowH); g.fillStyle = p.grid; g.fillRect(gx, Math.round(y) , gw, 1);
    }
    for (let b = 0; b <= 4; b++) { g.fillStyle = b % 2 ? p.grid : p.gridStrong; g.fillRect(Math.round(gx + (b / 4) * gw), gy, 1, gh); }
    const { notes, raw, cor } = tuneData();
    // target notes
    notes.forEach(([a, b, n]) => {
      const col = s.analyzer === "columns" ? PC[(n * 7) % 12] : t.a, y = ny(n) - rowH / 2 + 2;
      if (s.bandFill === "ink") { rr(g, tx(a), y, tx(b) - tx(a), rowH - 4, rowH / 2); g.fillStyle = A(t.a, 0.85); g.fill(); }
      else { rr(g, tx(a), y, tx(b) - tx(a), rowH - 4, s.ctlRadius + 2); g.fillStyle = A(col, 0.16); g.fill(); g.strokeStyle = A(col, 0.55); g.lineWidth = 1; g.stroke(); }
      txt(g, names[n % 12], tx(a) + 5, y + rowH / 2 + 1.5, s.bandFill === "ink" ? t.onA : A(col, 0.95), 9, { w: 600 });
    });
    const segs = (arr) => { const out = []; let cur = []; arr.forEach((q) => { if (!q) { if (cur.length) out.push(cur); cur = []; } else cur.push([tx(q[0]), ny(q[1])]); }); return out; };
    segs(raw).forEach((sg) => { line(g, sg); g.strokeStyle = s.bandFill === "ink" ? t.b : A(p.text, 0.45); g.lineWidth = s.bandFill === "ink" ? 2 : 1.2; g.stroke(); });
    if (s.analyzer === "columns") { let k = 0; segs(cor).forEach((sg) => { const n = notes[k++][2]; glowStroke(g, sg, PC[(n * 7) % 12], 2.2, 0); }); }
    else if (s.bandFill !== "ink") segs(cor).forEach((sg) => glowStroke(g, sg, t.a, 2.2, 10));
    // pull arrows for the selected note
    const [sa, sb, sn] = notes[3]; g.strokeStyle = A(p.text, 0.5); g.lineWidth = 1; for (let i = sa + 6; i < sb; i += 10) { const r = raw.find((q) => q && q[0] === i); if (!r) continue; g.beginPath(); g.moveTo(tx(i), ny(r[1])); g.lineTo(tx(i), ny(sn)); g.stroke(); }
    rr(g, tx(sa) - 2, ny(sn) - rowH / 2, tx(sb) - tx(sa) + 4, rowH, s.ctlRadius + 2); g.strokeStyle = p.focus; g.lineWidth = 1.5; g.stroke();
    // playhead (static frame of live data)
    g.fillStyle = p.text; g.fillRect(tx(118), gy, 1, gh);
    g.restore();
    // keyboard gutter
    for (let n = Math.ceil(lo); n <= hi; n++) { const blk = [1, 3, 6, 8, 10].includes(n % 12), y = ny(n) - rowH / 2;
      g.fillStyle = blk ? p.ctl : p.ctlHover; g.fillRect(12, y + 0.5, 24, rowH - 1);
      if (s.analyzer === "columns" && scale.includes(n % 12)) { g.fillStyle = PC[(n * 7) % 12]; g.fillRect(12, y + 0.5, 3, rowH - 1); }
      txt(g, names[n % 12] + (n % 12 === 0 ? "4" : ""), 33, y + rowH / 2 + 3, p.text2, 8, { align: "right" }); }
    // controls
    const cy = gy + gh + 10;
    if (s.knob === "bar") {
      bar(g, gx, cy, 150, 18, 0.05, "tune", "Retune", "0 ms", { focus: true });
      bar(g, gx, cy + 24, 150, 18, 0.3, "tune", "Humanize", "30 %");
      bar(g, gx + 160, cy, 150, 18, 0.5, "tune", "Formant", "0 st", { bipolar: true });
      bar(g, gx + 160, cy + 24, 150, 18, 1, "tune", "Mix", "100 %", { hover: true });
      segmented(g, gx + 320, cy, w - gx - 332, 18, ["C", "D", "E", "F", "G", "A", "B"], 0, "tune");
      segmented(g, gx + 320, cy + 24, w - gx - 332, 18, ["Major", "Minor", "Chrom.", "Custom"], 0, "tune");
    } else {
      [["Retune", 0.05, "0 ms", { focus: true }], ["Humanize", 0.3, "30 %"], ["Vibrato", 0.25, "25 %", { mod: 0.2 }], ["Formant", 0.5, "0 st", { bipolar: true }], ["Mix", 1, "100 %", { hover: true }]].forEach(([l, v, val, st], i) => knob(g, gx + 18 + i * 60, cy + 16, 13, v, "tune", l, val, st));
      segmented(g, gx + 320, cy + 2, w - gx - 332, 18, ["C", "D", "E", "F", "G", "A", "B"], 0, "tune");
      segmented(g, gx + 320, cy + 26, w - gx - 332, 18, ["Major", "Minor", "Chrom.", "Custom"], 0, "tune");
    }
  }

  // ---------- Shaper ----------
  function drawShaper(cv) {
    const { g, w, h } = setup(cv), p = P(), t = TOOL("shaper"), s = D.style;
    panel(g, 0, 0, w, h, "shaper", "Shaper", "1 bar · synced");
    const tabs = ["Volume", "Pan", "Filter", "Time"];
    segmented(g, 12, 30, 260, 18, tabs, D.shaperLane === "filter" ? 2 : 0, "shaper");
    const gx = 12, gy = 56, gw = w - 24, gh = h - gy - 50;
    well(g, gx, gy, gw, gh);
    g.save(); rr(g, gx, gy, gw, gh, s.ctlRadius); g.clip();
    for (let i = 0; i <= 16; i++) { g.fillStyle = i % 4 ? p.grid : p.gridStrong; g.fillRect(Math.round(gx + (i / 16) * gw), gy, 1, gh); }
    // curve: a sidechain-pump + gate figure, defined as points (x 0..1, y 0..1) with power bends
    const pts = [[0, 0.05], [0.06, 1], [0.25, 1], [0.25, 0.05], [0.31, 1], [0.5, 1], [0.5, 0.05], [0.56, 1], [0.70, 1], [0.70, 0.3], [0.75, 0.3], [0.75, 0.05], [0.81, 1], [1, 1]];
    const bends = [0.6, 0, 0, 0.6, 0, 0, 0.6, 0, 0, 0, 0, 0.6, 0];
    const val = (x) => { for (let i = 1; i < pts.length; i++) if (x <= pts[i][0]) { const [x0, y0] = pts[i - 1], [x1, y1] = pts[i]; if (x1 === x0) return y1; let u = (x - x0) / (x1 - x0); const b = bends[i - 1]; u = b > 0 ? 1 - Math.pow(1 - u, 1 + b * 4) : u; return y0 + (y1 - y0) * u; } return pts[pts.length - 1][1]; };
    const cy = (v) => gy + 8 + (1 - v) * (gh - 16);
    // processed audio underneath: a sustained pad shaped by the curve
    reseed(9); const n = Math.floor(gw / 2);
    for (let i = 0; i < n; i++) { const x = i / n, a = (0.55 + 0.25 * Math.sin(i * 0.9) * Math.sin(i * 0.13) + (rnd() - 0.5) * 0.2) * val(x), mid = gy + gh / 2, hgt = a * (gh * 0.42);
      if (D.shaperLane === "filter") { const cut = 200 * Math.pow(60, val(x)); g.fillStyle = A(rampHz(cut), 0.55); }
      else g.fillStyle = s.bandFill === "ink" ? A(t.b, 0.75) : A(p.text, 0.16);
      g.fillRect(gx + i * 2, mid - hgt, 1.4, hgt * 2); }
    const cp = []; for (let x = 0; x <= gw; x += 1) cp.push([gx + x, cy(val(x / gw))]);
    g.beginPath(); g.moveTo(gx, gy + gh); cp.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(gx + gw, gy + gh); g.closePath();
    if (s.bandFill === "ink") { g.save(); g.globalCompositeOperation = theme === "dark" ? "screen" : "multiply"; g.fillStyle = A(t.a, 0.8); g.fill(); g.restore(); }
    else if (D.shaperLane === "filter") { const gr = g.createLinearGradient(0, gy, 0, gy + gh); gr.addColorStop(0, A(rampHz(12000), 0.25)); gr.addColorStop(1, A(rampHz(200), 0.05)); g.fillStyle = gr; g.fill(); }
    else { const gr = g.createLinearGradient(0, gy, 0, gy + gh); gr.addColorStop(0, A(t.a, 0.22)); gr.addColorStop(1, A(t.a, 0.0)); g.fillStyle = gr; g.fill(); }
    glowStroke(g, cp, s.bandFill === "ink" ? (theme === "dark" ? "#fff" : "#111") : D.shaperLane === "filter" ? p.text : t.a, 2, 10);
    // handles
    pts.forEach(([x, y], i) => { const hx = gx + x * gw, hy = cy(y), sel = i === 9; rr(g, hx - 4, hy - 4, 8, 8, s.handle === "square" ? 1 : 4); g.fillStyle = sel ? p.focus : s.bandFill === "ink" ? (theme === "dark" ? "#fff" : "#111") : D.shaperLane === "filter" ? p.text : t.a; g.fill(); if (i > 0 && bends[i - 1] > 0) { const mx = gx + ((pts[i - 1][0] + x) / 2) * gw, my = cy(val((pts[i - 1][0] + x) / 2)); g.beginPath(); g.arc(mx, my, 3, 0, 7); g.strokeStyle = p.text2; g.lineWidth = 1; g.stroke(); } });
    // playhead + live value
    const ph = 0.6; g.fillStyle = p.text; g.fillRect(gx + ph * gw, gy, 1, gh); g.beginPath(); g.arc(gx + ph * gw, cy(val(ph)), 5, 0, 7); g.fillStyle = p.text; g.fill();
    g.restore();
    const by = gy + gh + 10;
    if (s.knob === "bar") {
      bar(g, gx, by, 170, 18, 0.8, "shaper", "Depth", "80 %", { focus: true }); bar(g, gx + 178, by, 170, 18, 0.2, "shaper", "Smooth", "2 ms"); bar(g, gx + 356, by, 150, 18, 0.5, "shaper", "Phase", "0°", { mod: 0.1 });
      segmented(g, w - 172, by, 160, 18, ["1/4", "1/2", "1 bar", "2 bar"], 2, "shaper");
    } else {
      [["Depth", 0.8, "80 %", { focus: true }], ["Smooth", 0.2, "2 ms"], ["Phase", 0.5, "0°", { mod: 0.1 }]].forEach(([l, v, val2, st], i) => { const kx = gx + 214 + i * 82; knob(g, kx, by + 9, 8, v, "shaper", null, null, st); txt(g, l, kx + 18, by + 7, p.text2, 10); txt(g, val2, kx + 18, by + 19, p.text, 10, { mono: s.valueMono }); });
      segmented(g, gx, by, 190, 18, ["1/4", "1/2", "1 bar", "2 bar"], 2, "shaper");
      chip(g, w - 98, by, 86, 18, "Draw ✎", true, "shaper");
    }
  }

  // ---------- control vocabulary sheet ----------
  function drawControls(cv) {
    const { g, w, h } = setup(cv), p = P(), s = D.style;
    rr(g, 0, 0, w, h, s.panelRadius); g.fillStyle = p.devBody; g.fill();
    const states = [["rest", {}], ["hover", { hover: true }], ["pressed", { pressed: true }], ["focus", { focus: true }], ["modulated", { mod: 0.18 }], ["bipolar", { bipolar: true }], ["disabled", { disabled: true }]];
    states.forEach(([n, st], i) => {
      const x = 46 + i * 84;
      txt(g, n, x, 16, p.text3, 9, { align: "center", mono: true });
      if (s.knob === "bar") { knob(g, x, 46, 16, st.bipolar ? 0.7 : 0.62, "eq", null, null, st); bar(g, x - 38, 76, 76, 18, st.bipolar ? 0.72 : 0.62, "eq", null, st.bipolar ? "+2.4" : "62 %", st); }
      else knob(g, x, 48, 17, st.bipolar ? 0.7 : 0.62, "eq", "Gain", st.bipolar ? "+2.4 dB" : "62 %", st);
    });
    const y2 = 116;
    chip(g, 12, y2, 64, 20, "Off", false, "comp"); chip(g, 82, y2, 64, 20, "On", true, "comp"); chip(g, 152, y2, 64, 20, "Hover", false, "comp", { hover: true }); chip(g, 222, y2, 64, 20, "Focus", true, "comp", { focus: true });
    segmented(g, 300, y2, 240, 20, ["Clean", "Warm", "Hot", "Fuzz"], 1, "sat");
    readout(g, 560, y2 - 4, "Gain reduction", "−6.2", "dB", "comp");
  }

  // ---------- family strip ----------
  function drawFamily(cv) {
    const { g, w, h } = setup(cv), p = P(), s = D.style;
    const devs = [["eq", "EQ"], ["comp", "Compressor"], ["multi", "Multiband"], ["sat", "Saturator"], ["limit", "Limiter"], ["delay", "Delay"], ["tune", "Tune"], ["shaper", "Shaper"], ["good", "Goodizer"]];
    const dw = (w - (devs.length - 1) * 6) / devs.length;
    devs.forEach(([id, name], i) => {
      const x = i * (dw + 6), t = TOOL(id);
      panel(g, x, 0, dw, h, id, name, null);
      const bx = x + 8, by = 30, bw = dw - 16, bh = 64;
      well(g, bx, by, bw, bh);
      g.save(); rr(g, bx, by, bw, bh, s.ctlRadius); g.clip();
      const pts = []; for (let k = 0; k <= 40; k++) { const u = k / 40; let v;
        switch (id) { case "eq": v = 0.5 + 0.25 * Math.exp(-Math.pow((u - 0.3) * 6, 2)) - 0.2 * Math.exp(-Math.pow((u - 0.72) * 9, 2)); break;
          case "comp": v = u < 0.55 ? u : 0.55 + (u - 0.55) * 0.3; v = v * 0.9 + 0.05; break;
          case "multi": v = [0.6, 0.4, 0.7][Math.min(2, Math.floor(u * 3))]; break;
          case "sat": v = 0.5 + 0.42 * Math.tanh((u - 0.5) * 5); break;
          case "limit": v = Math.min(0.8, u * 1.2); break;
          case "delay": v = 0.1 + [0.8, 0.55, 0.36, 0.22, 0.12].reduce((a, b2, j) => a + (Math.abs(u - (0.08 + j * 0.2)) < 0.02 ? b2 : 0), 0); break;
          case "tune": v = [0.3, 0.5, 0.42, 0.7][Math.min(3, Math.floor(u * 4))]; break;
          case "shaper": v = 0.1 + 0.8 * Math.pow((u * 4) % 1, 0.4); break;
          default: v = 0.5 + 0.35 * Math.sin(u * 9) * Math.exp(-u * 1.5); }
        pts.push([bx + u * bw, by + bh - v * bh]); }
      const col = s.analyzer === "columns" && id === "eq" ? rampHz(1000) : t.a;
      g.beginPath(); g.moveTo(bx, by + bh); pts.forEach((q) => g.lineTo(q[0], q[1])); g.lineTo(bx + bw, by + bh); g.closePath();
      if (s.bandFill === "ink") { g.fillStyle = A(t.a, 0.85); g.fill(); line(g, pts); g.strokeStyle = t.b; g.lineWidth = 2; g.stroke(); }
      else if (s.analyzer === "columns") { const gr = g.createLinearGradient(bx, 0, bx + bw, 0); RAMP.forEach(([f, c], j) => gr.addColorStop(j / (RAMP.length - 1), A(c, 0.35))); g.fillStyle = gr; g.fill(); glowStroke(g, pts, p.text, 1.5, 0); }
      else { const gr = g.createLinearGradient(0, by, 0, by + bh); gr.addColorStop(0, A(col, 0.3)); gr.addColorStop(1, A(col, 0)); g.fillStyle = gr; g.fill(); glowStroke(g, pts, col, 1.6, 8); }
      g.restore();
      if (s.knob === "bar") { bar(g, bx, by + bh + 8, bw, 16, 0.6, id, null, "60 %"); bar(g, bx, by + bh + 28, bw, 16, 0.35, id, null, "35 %"); bar(g, bx, by + bh + 48, bw, 16, 0.8, id, null, "80 %"); }
      else { knob(g, bx + bw * 0.25, by + bh + 30, 12, 0.6, id, null, null); knob(g, bx + bw * 0.75, by + bh + 30, 12, 0.35, id, null, null); txt(g, "−4.5", bx + bw * 0.25, by + bh + 58, p.text, 10, { align: "center", mono: s.valueMono, w: s.valueWeight }); txt(g, "62 %", bx + bw * 0.75, by + bh + 58, p.text, 10, { align: "center", mono: s.valueMono, w: s.valueWeight }); }
    });
  }

  function swatches() {
    const host = document.getElementById("swatches"); if (!host) return;
    const p = P(); host.innerHTML = "";
    const groups = [["Base (shared with Studio " + (theme === "dark" ? "Dark" : "Light") + ")", D.swatchKeys.map((k) => [k, p[k]])],
      ["Tool hues", Object.keys(D.tools).map((k) => [k, TOOL(k).a, TOOL(k).b])]];
    groups.forEach(([title, items]) => {
      const sec = document.createElement("div"); sec.className = "swgroup"; sec.innerHTML = `<h4>${title}</h4>`;
      const row = document.createElement("div"); row.className = "swrow";
      items.forEach(([k, c, c2]) => { const d = document.createElement("div"); d.className = "sw";
        d.innerHTML = `<i style="background:${c}"></i>${c2 ? `<i class="b" style="background:${c2}"></i>` : ""}<b>${k}</b><code>${c}${c2 ? " · " + c2 : ""}</code>`; row.appendChild(d); });
      sec.appendChild(row); host.appendChild(sec);
    });
  }

  const DRAW = { eq: drawEQ, comp: drawComp, tune: drawTune, shaper: drawShaper, controls: drawControls, family: drawFamily };
  function render() {
    document.documentElement.dataset.theme = theme;
    document.querySelectorAll("canvas[data-draw]").forEach((cv) => { D = (window.DIRECTIONS && window.DIRECTIONS[cv.dataset.dir]) || window.DIRECTION; DRAW[cv.dataset.draw](cv); });
    D = window.DIRECTION; swatches();
  }
  window.addEventListener("DOMContentLoaded", () => {
    document.querySelectorAll("[data-set-theme]").forEach((b) => b.addEventListener("click", () => { theme = b.dataset.setTheme; document.querySelectorAll("[data-set-theme]").forEach((x) => x.setAttribute("aria-pressed", x === b)); render(); }));
    if (document.fonts && document.fonts.ready) document.fonts.ready.then(render); else render();
    render();
  });
})();
