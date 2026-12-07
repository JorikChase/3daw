// R14 rev 3: three truly different looks on the D58 base (data + neon + brutal + sci-fi panels).
// Same content in each: a Live-style workspace (top bar, browser, arrangement with linked clips and
// playlists, a detached floating editor, compact rack summaries) and full editor areas for EQ,
// compressor, Tune and shaper. Each look has its OWN layout, shape language, type, controls and
// data drawing. Canvas 2D, no assets, still frames (D36). Fonts are macOS system stand-ins for render.
(function () {
  "use strict";

  // ============================ shared helpers + data ============================
  function rgb(h) { h = h.replace("#", ""); return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16)); }
  function A(h, a) { const [r, g, b] = rgb(h); return `rgba(${r},${g},${b},${a})`; }
  let seed = 1; const rs = (s) => (seed = s); const rnd = () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
  function n1(x, s) { const i = Math.floor(x), f = x - i, h = (n) => { const v = Math.sin((n + s * 131.7) * 12.9898) * 43758.5453; return v - Math.floor(v); }; const u = f * f * (3 - 2 * f); return h(i) * (1 - u) + h(i + 1) * u; }
  function setup(cv) { const dpr = Math.min(2, window.devicePixelRatio || 1), w = +cv.dataset.w, h = +cv.dataset.h; cv.width = w * dpr; cv.height = h * dpr; cv.style.width = w + "px"; cv.style.height = h + "px"; const g = cv.getContext("2d"); g.setTransform(dpr, 0, 0, dpr, 0, 0); return { g, w, h }; }
  function T(g, s, x, y, col, font, o) { o = o || {}; g.font = font; g.fillStyle = col; g.textAlign = o.a || "left"; g.textBaseline = o.b || "alphabetic"; g.letterSpacing = (o.t || 0) + "px"; g.fillText(s, x, y); g.letterSpacing = "0px"; }
  function TW(g, s, font, t) { g.font = font; g.letterSpacing = (t || 0) + "px"; const w = g.measureText(s).width; g.letterSpacing = "0px"; return w; }
  function line(g, pts) { g.beginPath(); pts.forEach((p, i) => (i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1]))); }
  function poly(g, pts) { line(g, pts); g.closePath(); }
  function glow(g, col, b, fn) { g.save(); g.shadowColor = col; g.shadowBlur = b; fn(); g.restore(); fn(); }
  function clip(g, x, y, w, h, fn) { g.save(); g.beginPath(); g.rect(x, y, w, h); g.clip(); fn(); g.restore(); }

  const FS = 48000; const LX = (f, x, w) => x + (Math.log(f / 20) / Math.log(1000)) * w; const XL = (px, x, w) => 20 * Math.pow(1000, (px - x) / w);
  function bq(t, f, gd, q) { const A_ = Math.pow(10, gd / 40), w0 = 2 * Math.PI * f / FS, c = Math.cos(w0), s = Math.sin(w0), al = s / (2 * q);
    if (t === "pk") return [1 + al * A_, -2 * c, 1 - al * A_, 1 + al / A_, -2 * c, 1 - al / A_]; if (t === "hp") return [(1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + al, -2 * c, 1 - al];
    const sq = 2 * Math.sqrt(A_) * al; if (t === "ls") return [A_ * (A_ + 1 - (A_ - 1) * c + sq), 2 * A_ * (A_ - 1 - (A_ + 1) * c), A_ * (A_ + 1 - (A_ - 1) * c - sq), A_ + 1 + (A_ - 1) * c + sq, -2 * (A_ - 1 + (A_ + 1) * c), A_ + 1 + (A_ - 1) * c - sq];
    return [A_ * (A_ + 1 + (A_ - 1) * c + sq), -2 * A_ * (A_ - 1 + (A_ + 1) * c), A_ * (A_ + 1 + (A_ - 1) * c - sq), A_ + 1 - (A_ - 1) * c + sq, 2 * (A_ - 1 - (A_ + 1) * c), A_ + 1 - (A_ - 1) * c - sq]; }
  function mag(c, f) { const w = 2 * Math.PI * f / FS, c1 = Math.cos(w), s1 = Math.sin(w), c2 = Math.cos(2 * w), s2 = Math.sin(2 * w); const nr = c[0] + c[1] * c1 + c[2] * c2, ni = -(c[1] * s1 + c[2] * s2), dr = c[3] + c[4] * c1 + c[5] * c2, di = -(c[4] * s1 + c[5] * s2); return 10 * Math.log10((nr * nr + ni * ni) / (dr * dr + di * di)); }
  const BANDS = [["HP", "hp", 36, 0, 0.8], ["LS", "ls", 110, 3.5, 0.7], ["BELL", "pk", 380, -4.5, 1.4], ["BELL", "pk", 2400, 3, 0.9], ["BELL", "pk", 6300, -5.5, 5], ["HS", "hs", 11000, 2.5, 0.7]].map(([n, t, f, gd, q], i) => ({ n, t, f, g: gd, q, i: i + 1, c: bq(t, f, gd, q) }));
  const SEL = 2; const eq = (f) => BANDS.reduce((s, b) => s + mag(b.c, f), 0);
  const spec = (f, s) => -26 - 3.2 * Math.log2(Math.max(f, 40) / 100) + 8 * Math.exp(-Math.pow(Math.log2(f / 62), 2) * 3) + 4 * Math.exp(-Math.pow(Math.log2(f / 220), 2) * 2) + 3 * Math.exp(-Math.pow(Math.log2(f / 3000), 2) * 1.5) + (n1(Math.log2(f) * 7, s || 1) - 0.5) * 7 - (f < 30 ? (30 - f) * 1.5 : 0);
  const wav = (i, s) => { const env = 0.22 + 0.78 * Math.exp(-((i % 48) / 11)); return Math.min(1, env * (0.55 + 0.45 * n1(i * 0.7, s))); };
  const COMP = (() => { rs(3); const N = 300, inp = [], gr = []; let env = 0; for (let i = 0; i < N; i++) { const kick = Math.exp(-(i % 30) / 5) * 0.92, body = 0.36 + 0.1 * Math.sin(i / 9) + (rnd() - 0.5) * 0.12, lv = Math.min(1, Math.max(kick, body)); const db = -40 + lv * 40, tgt = Math.max(0, db + 18) * 0.75; env = tgt > env ? env + (tgt - env) * 0.6 : env + (tgt - env) * 0.12; inp.push(lv); gr.push(env); } return { inp, gr }; })();
  const cmap = (d) => { const thr = -18, r = 4, k = 6, o = d - thr; if (2 * o < -k) return d; if (2 * Math.abs(o) <= k) return d + ((1 / r - 1) * Math.pow(o + k / 2, 2)) / (2 * k); return thr + o / r; };
  const NOTES = [[0, 26, 64], [28, 58, 66], [60, 88, 67], [92, 140, 69], [144, 170, 67], [172, 210, 64]];
  const PITCH = (() => { rs(5); const raw = [], cor = []; NOTES.forEach(([a, b, n], k) => { const off = [0.32, -0.28, 0.22, -0.35, 0.27, -0.2][k]; for (let i = a; i <= b; i++) { const u = (i - a) / (b - a), sc = Math.exp(-u * 9) * -0.9, vib = 0.18 * Math.sin(i * 0.55) * Math.min(1, u * 2.5); raw.push([i, n + off + sc + vib + (rnd() - 0.5) * 0.05]); cor.push([i, n + sc * 0.15 + vib * 0.25]); } raw.push(null); cor.push(null); }); return { raw, cor }; })();
  const SPTS = [[0, 0.05], [0.06, 1], [0.25, 1], [0.25, 0.05], [0.31, 1], [0.5, 1], [0.5, 0.05], [0.56, 1], [0.7, 1], [0.7, 0.3], [0.75, 0.3], [0.75, 0.05], [0.81, 1], [1, 1]];
  const SB = [0.6, 0, 0, 0.6, 0, 0, 0.6, 0, 0, 0, 0, 0.6, 0];
  const sval = (x) => { for (let i = 1; i < SPTS.length; i++) if (x <= SPTS[i][0]) { const [x0, y0] = SPTS[i - 1], [x1, y1] = SPTS[i]; if (x1 === x0) return y1; let u = (x - x0) / (x1 - x0); if (SB[i - 1] > 0) u = 1 - Math.pow(1 - u, 1 + SB[i - 1] * 4); return y0 + (y1 - y0) * u; } return 1; };
  const NN = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];
  // tracks: clips with link groups (linked clips) and playlists (takes)
  const TRACKS = [
    { n: "KICK", vol: "-6.0", pl: "1/1", clips: [[0, 8, "A"], [8, 8, "A"], [16, 8, "A"], [24, 8, "A"]] },
    { n: "BASS", vol: "-9.2", pl: "2/3", clips: [[0, 16, "B"], [16, 16, "B"]] },
    { n: "VOX", vol: "-3.1", pl: "3/5", clips: [[4, 10, ""], [18, 12, ""]], dev: true },
    { n: "PAD", vol: "-14.0", pl: "1/1", clips: [[0, 32, ""]] },
    { n: "HATS", vol: "-11.0", pl: "1/2", clips: [[2, 6, "C"], [10, 6, "C"], [18, 6, "C"], [26, 6, "C"]] },
  ];
  const BROWSER = ["Drums", "Bass", "Vocals", "FX", "Devices", "Plug-ins", "Samples", "Online sounds"];

  // ============================ LOOK A · TERMINAL ============================
  // Ultra-dense grid, monochrome + one acid neon, hairline boxes, 10 px mono, numeric drag fields,
  // data as 1 px lines and raw number columns.
  const TA = { bg: "#000000", box: "#262626", grid: "#121212", text: "#c8c8c8", dim: "#5c5c5c", neon: "#c6ff00", hot: "#ff3b30", inv: "#000000" };
  const FA = (s, w) => `${w || 400} ${s || 10}px Menlo, 'SF Mono', ui-monospace, monospace`;
  function A_box(g, x, y, w, h, title, right) { g.strokeStyle = TA.box; g.lineWidth = 1; g.strokeRect(Math.round(x) + 0.5, Math.round(y) + 0.5, Math.round(w) - 1, Math.round(h) - 1);
    if (title) { const tw = TW(g, title, FA(10, 700)) + 10; g.fillStyle = TA.bg; g.fillRect(x + 8, y - 6, tw, 12); T(g, title, x + 13, y + 4, TA.neon, FA(10, 700)); }
    if (right) { const tw = TW(g, right, FA(10)) + 10; g.fillStyle = TA.bg; g.fillRect(x + w - 8 - tw, y - 6, tw, 12); T(g, right, x + w - 13, y + 4, TA.dim, FA(10), { a: "right" }); } }
  function A_dots(g, x, y, w, h, step) { g.fillStyle = TA.grid; for (let yy = y; yy < y + h; yy += step) for (let xx = x; xx < x + w; xx += step) g.fillRect(xx, yy, 1, 1); }
  function A_field(g, x, y, w, label, val, unit, o) { o = o || {}; // numeric drag field: LABEL [ value ] with a 1 px fill rule
    T(g, label, x, y + 10, TA.dim, FA(10)); const fx = x + (o.lw || 64), fw = w - (o.lw || 64);
    if (o.focus) { g.fillStyle = TA.neon; g.fillRect(fx, y, fw, 14); }
    T(g, "[", fx, y + 10, o.focus ? TA.inv : TA.dim, FA(10)); T(g, "]", fx + fw - 6, y + 10, o.focus ? TA.inv : TA.dim, FA(10));
    T(g, val + (unit ? " " + unit : ""), fx + fw - 10, y + 10, o.focus ? TA.inv : TA.text, FA(10, 700), { a: "right" });
    if (o.v != null) { g.fillStyle = o.focus ? TA.inv : TA.neon; g.fillRect(fx + 8, y + 12, (fw - 18) * o.v, 1); } }
  function A_top(g, x, y, w) { g.fillStyle = TA.bg; g.fillRect(x, y, w, 20); g.fillStyle = TA.box; g.fillRect(x, y + 20, w, 1);
    const items = [["3DAW", TA.neon, 700], ["│", TA.box], ["▶ PLAY", TA.neon, 700], ["■ STOP", TA.text], ["● REC", TA.hot], ["│", TA.box], ["POS 033.2.4.120", TA.text], ["BPM 124.000", TA.text], ["SIG 4/4", TA.text], ["LOOP 033-041", TA.dim], ["│", TA.box], ["KEY C MAJ", TA.dim], ["QUANT 1/16", TA.dim], ["│", TA.box], ["CPU 012%", TA.text], ["DSK 001%", TA.dim], ["PEERS 3", TA.text], ["MCP ON", TA.neon], ["SR 48000", TA.dim], ["BUF 128", TA.dim]];
    let cx = x + 8; items.forEach(([s, c, wt]) => { T(g, s, cx, y + 14, c, FA(10, wt)); cx += TW(g, s, FA(10, wt)) + 14; });
    T(g, "⌘K >_", x + w - 8, y + 14, TA.neon, FA(10, 700), { a: "right" }); }
  function A_wave(g, x, y, w, h, s, col) { for (let px = 0; px < w; px++) { const a = wav(px * 0.5, s) * h * 0.46; g.fillStyle = col; g.fillRect(x + px, y + h / 2 - a, 1, a * 2); } }
  function A_arr(g, x, y, w, h) { A_box(g, x, y, w, h, "ARRANGE", "033.1 — 041.1 · 5 TRACKS · 3 LINK GROUPS");
    const hx = 210, ty = y + 22, th = (h - 30) / TRACKS.length, cw = (w - hx - 10) / 32;
    for (let b = 0; b <= 32; b++) { const bx = x + hx + b * cw; g.fillStyle = b % 4 ? TA.grid : "#1d1d1d"; g.fillRect(Math.round(bx), y + 12, 1, h - 16); if (b % 4 === 0) T(g, String(33 + b / 4), bx + 2, y + 20, TA.dim, FA(9)); }
    T(g, "#  NAME   M S R  VOL    PL", x + 8, y + 20, TA.dim, FA(9));
    TRACKS.forEach((t, i) => { const yy = ty + i * th; g.fillStyle = TA.box; g.fillRect(x + 4, yy + th, w - 8, 1);
      T(g, String(i + 1).padStart(2, "0") + " " + t.n.padEnd(6) + " · · ·  " + t.vol.padStart(5) + "  " + t.pl, x + 8, yy + 14, i === 2 ? TA.neon : TA.text, FA(10));
      if (t.dev) T(g, "└ EQ › COMP › TUNE", x + 8, yy + 28, TA.dim, FA(9));
      t.clips.forEach(([s0, len, link], k) => { const cx = x + hx + s0 * cw + 1, cwd = len * cw - 2; g.strokeStyle = link ? TA.neon : TA.box; g.lineWidth = 1; g.strokeRect(Math.round(cx) + 0.5, Math.round(yy + 3) + 0.5, Math.round(cwd) - 1, Math.round(th - 6) - 1);
        clip(g, cx, yy + 4, cwd, th - 8, () => A_wave(g, cx + 2, yy + 13, cwd - 4, th - 18, i * 3 + (link ? 0 : k), "#3e3e3e"));
        T(g, (link ? "[" + link + (k + 1) + "] " : "") + t.n.toLowerCase() + "_" + String(k + 1).padStart(2, "0"), cx + 3, yy + 12, link ? TA.neon : TA.dim, FA(9)); }); });
    const ph = x + hx + 13.5 * cw; g.fillStyle = TA.neon; g.fillRect(Math.round(ph), y + 12, 1, h - 16); }
  function A_browser(g, x, y, w, h) { A_box(g, x, y, w, h, "BROWSE", "LOCAL");
    BROWSER.forEach((b, i) => T(g, (i === 2 ? "▾ " : "▸ ") + b.toUpperCase(), x + 8, y + 20 + i * 14, i === 2 ? TA.neon : TA.text, FA(10)));
    ["vox_lead_take3.wav   02:14", "vox_dbl_L.wav        02:14", "vox_dbl_R.wav        02:14", "adlib_04.wav         00:06", "breath_kit.wav       00:41"].forEach((s, i) => { if (i === 0) { g.fillStyle = TA.neon; g.fillRect(x + 4, y + 132 + i * 13, w - 8, 13); } T(g, "  " + s, x + 8, y + 142 + i * 13, i === 0 ? TA.inv : TA.dim, FA(9)); });
    T(g, "SCOPE: ALL  >ACT @TRK #DEV S: O:", x + 8, y + h - 8, TA.dim, FA(9)); }
  function A_rack(g, x, y, w, h) { A_box(g, x, y, w, h, "DEVICES · VOX", "3 IN CHAIN · DOUBLE-CLICK = OPEN EDITOR AREA");
    const dw = (w - 30) / 3;
    // EQ summary
    let dx = x + 10; A_box(g, dx, y + 14, dw, h - 22, "01 EQ", "6/8 BANDS"); const px = dx + 8, pw = dw * 0.45, py = y + 28, ph = h - 46;
    A_dots(g, px, py, pw, ph, 6); line(g, Array.from({ length: Math.floor(pw) }, (_, k) => [px + k, py + ph / 2 - eq(XL(px + k, px, pw)) * (ph / 36)])); g.strokeStyle = TA.neon; g.lineWidth = 1; g.stroke();
    BANDS.forEach((b, i) => T(g, `${b.i} ${b.n.padEnd(4)} ${String(b.f).padStart(5)} ${(b.g >= 0 ? "+" : "") + b.g.toFixed(1)}`, px + pw + 10, py + 10 + i * 12, i === SEL ? TA.neon : TA.text, FA(9)));
    // COMP summary
    dx += dw + 5; A_box(g, dx, y + 14, dw, h - 22, "02 COMP", "SC KICK"); const gx = dx + 8, gw = dw - 120;
    line(g, COMP.gr.slice(0, Math.floor(gw)).map((v, k) => [gx + k, py + (v / 12) * ph])); g.strokeStyle = TA.neon; g.stroke(); g.fillStyle = TA.box; g.fillRect(gx, py, gw, 1);
    [["THR", "-18.0"], ["RAT", "4.0:1"], ["ATK", "3.0ms"], ["REL", "80ms"], ["GR", "-6.2"]].forEach(([k, v], i) => T(g, k.padEnd(4) + v.padStart(7), gx + gw + 10, py + 10 + i * 12, i === 4 ? TA.hot : TA.text, FA(9)));
    // TUNE summary
    dx += dw + 5; A_box(g, dx, y + 14, dw, h - 22, "03 TUNE", "C MAJ · HARD"); T(g, "NOTE  A4   −35¢ → 0¢", dx + 10, py + 12, TA.neon, FA(10, 700)); T(g, "RETUNE 0ms  HUMAN 30%  MIX 100%", dx + 10, py + 28, TA.text, FA(9));
    const tx = dx + 10, tw = dw - 20; line(g, PITCH.raw.filter(Boolean).map((p) => [tx + (p[0] / 210) * tw, py + ph - (p[1] - 62) * (ph - 30) / 9])); g.strokeStyle = "#555"; g.stroke(); line(g, PITCH.cor.filter(Boolean).map((p) => [tx + (p[0] / 210) * tw, py + ph - (p[1] - 62) * (ph - 30) / 9])); g.strokeStyle = TA.neon; g.stroke(); }
  function A_float(g, x, y, w, h) { g.fillStyle = TA.bg; g.fillRect(x, y, w, h); g.strokeStyle = TA.neon; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, h - 1); g.fillStyle = TA.neon; g.fillRect(x, y, w, 14); T(g, "SHAPER · VOX · DETACHED WINDOW", x + 6, y + 10, TA.inv, FA(9, 700)); T(g, "⇲ DOCK  ✕", x + w - 6, y + 10, TA.inv, FA(9, 700), { a: "right" });
    const px = x + 8, pw = w - 16, py = y + 22, ph = h - 50; A_dots(g, px, py, pw, ph, 6); line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph - sval(k / pw) * ph])); g.strokeStyle = TA.neon; g.stroke();
    A_field(g, px, y + h - 22, 120, "DEPTH", "80", "%", { lw: 40, v: 0.8 }); A_field(g, px + 130, y + h - 22, 120, "RATE", "1 BAR", "", { lw: 34 }); }
  function A_workspace(g, w, h) { g.fillStyle = TA.bg; g.fillRect(0, 0, w, h); A_top(g, 0, 0, w); A_browser(g, 6, 30, 200, h - 250); A_arr(g, 212, 30, w - 218, h - 250); A_rack(g, 6, h - 212, w - 12, 206); A_float(g, w - 420, 300, 400, 180); }
  // ---- editors ----
  function A_editorFrame(g, w, h, name, path) { g.fillStyle = TA.bg; g.fillRect(0, 0, w, h); g.fillStyle = TA.box; g.fillRect(0, 18, w, 1);
    T(g, "AREA ▾ " + name, 8, 13, TA.neon, FA(10, 700)); T(g, path, 160, 13, TA.dim, FA(10)); T(g, "⇱ DETACH   ⊟ SPLIT   ⤢ MAX   ✕", w - 8, 13, TA.text, FA(10), { a: "right" }); }
  function A_eq(g, w, h) { A_editorFrame(g, w, h, "EQ", "VOX › 01 EQ · 8 BANDS · ZERO LATENCY · OVERSAMPLE 1X · ANALYZER POST 1/24 OCT");
    const px = 50, py = 34, pw = w - 470, ph = h - 120; A_box(g, px - 40, py - 6, pw + 50, ph + 30, "RESPONSE", "±18 dB · 20 Hz–20 kHz"); A_dots(g, px, py, pw, ph, 8);
    [30, 50, 100, 200, 500, 1000, 2000, 5000, 10000].forEach((f) => { const gx = LX(f, px, pw); g.fillStyle = "#1e1e1e"; g.fillRect(Math.round(gx), py, 1, ph); T(g, f >= 1000 ? f / 1000 + "k" : String(f), gx + 2, py + ph + 12, TA.dim, FA(9)); });
    for (let d = -18; d <= 18; d += 6) { const yy = py + ph / 2 - d * (ph / 40); g.fillStyle = d ? "#1a1a1a" : "#333"; g.fillRect(px, Math.round(yy), pw, 1); T(g, (d > 0 ? "+" : "") + d, px - 6, yy + 3, TA.dim, FA(9), { a: "right" }); }
    line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph - ((spec(XL(px + k, px, pw)) + eq(XL(px + k, px, pw)) + 90) / 90) * ph])); g.strokeStyle = "#5a5a5a"; g.lineWidth = 1; g.stroke();
    line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph - ((spec(XL(px + k, px, pw)) + 90) / 90) * ph])); g.strokeStyle = "#2a2a2a"; g.stroke();
    line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph / 2 - eq(XL(px + k, px, pw)) * (ph / 40)])); g.strokeStyle = TA.neon; g.lineWidth = 1.2; g.stroke();
    BANDS.forEach((b, i) => { const hx = LX(b.f, px, pw), hy = py + ph / 2 - (b.t === "hp" ? 0 : b.g) * (ph / 40); if (i === SEL) { g.fillStyle = TA.neon; g.fillRect(hx - 6, hy - 6, 12, 12); T(g, String(b.i), hx, hy + 3, TA.inv, FA(9, 700), { a: "center" }); g.fillStyle = TA.neon; g.fillRect(hx, py, 1, ph); T(g, "380.0 Hz  −4.50 dB  Q 1.40", hx + 8, py + 12, TA.neon, FA(10, 700)); }
      else { g.strokeStyle = TA.neon; g.strokeRect(hx - 5.5, hy - 5.5, 11, 11); T(g, String(b.i), hx, hy + 3, TA.neon, FA(9), { a: "center" }); } });
    // band table
    const tx = w - 400, ty = 34; A_box(g, tx, ty - 6, 390, 220, "BANDS", "↑↓ SELECT · ⏎ EDIT");
    T(g, "#  ON  TYPE   FREQ Hz   GAIN dB    Q   DYN  SOLO", tx + 10, ty + 12, TA.dim, FA(10));
    BANDS.concat([{ i: 7, n: "—", f: 0 }, { i: 8, n: "—", f: 0 }]).forEach((b, i) => { const yy = ty + 30 + i * 18; if (i === SEL) { g.fillStyle = TA.neon; g.fillRect(tx + 4, yy - 12, 382, 16); }
      const s = b.f ? `${b.i}  ■   ${b.n.padEnd(5)} ${b.f.toFixed(1).padStart(8)}   ${((b.g >= 0 ? "+" : "") + b.g.toFixed(2)).padStart(6)}  ${b.q.toFixed(2).padStart(5)}   ${i === 4 ? "■" : "·"}    ·` : `${b.i}  □   —`;
      T(g, s, tx + 10, yy, i === SEL ? TA.inv : b.f ? TA.text : TA.dim, FA(10, i === SEL ? 700 : 400)); });
    // selected band fields
    A_box(g, tx, ty + 228, 390, 150, "BAND 3 · BELL", "DRAG ↕ · ⇧ FINE · DBL-CLICK TYPE");
    [["FREQ", "380.0", "Hz", 0.42], ["GAIN", "−4.50", "dB", 0.375, true], ["Q", "1.400", "", 0.35], ["DYN RANGE", "0.0", "dB", 0], ["DYN THRESH", "−24.0", "dB", 0.6], ["SIDECHAIN", "OFF", "", null]].forEach(([l, v, u, vv, f], i) => A_field(g, tx + 10, ty + 244 + i * 20, 370, l, v, u, { lw: 90, v: vv, focus: f }));
    // analyzer numeric column
    A_box(g, tx, ty + 386, 390, h - ty - 400, "ANALYZER · PEAK BINS", "dBFS");
    for (let r = 0; r < Math.floor((h - ty - 420) / 12); r++) { const f = Math.round(40 * Math.pow(1.45, r)); T(g, `${String(f).padStart(6)} Hz  ${spec(f).toFixed(1).padStart(6)}  ${"▮".repeat(Math.max(0, Math.round((spec(f) + 60) / 4)))}`, tx + 10, ty + 404 + r * 12, r === 3 ? TA.neon : TA.dim, FA(9)); }
    A_field(g, 10, h - 28, 200, "OUTPUT", "0.00", "dB", { lw: 60, v: 0.5 }); A_field(g, 220, h - 28, 200, "MIX", "100", "%", { lw: 40, v: 1 }); A_field(g, 430, h - 28, 260, "MODE", "STEREO · ZERO LAT", "", { lw: 40 }); }
  function A_comp(g, w, h) { A_editorFrame(g, w, h, "COMPRESSOR", "VOX › 02 COMP · FEED-FORWARD · RMS 10ms · SIDECHAIN KICK (HP 80 Hz)");
    const tx = 10, ty = 34, ts = h - 120; A_box(g, tx, ty - 6, ts + 40, ts + 30, "TRANSFER", "IN → OUT dB"); const px = tx + 30, py = ty + 8; A_dots(g, px, py, ts, ts, 8);
    line(g, [[px, py + ts], [px + ts, py]]); g.strokeStyle = "#2a2a2a"; g.stroke(); line(g, Array.from({ length: 61 }, (_, i) => [px + (i / 60) * ts, py + ts - ((cmap(-60 + i) + 60) / 60) * ts])); g.strokeStyle = TA.neon; g.lineWidth = 1.2; g.stroke();
    g.fillStyle = TA.neon; g.fillRect(px + (51 / 60) * ts - 3, py + ts - ((cmap(-9) + 60) / 60) * ts - 3, 6, 6);
    const hx = tx + ts + 60, hw = w - hx - 300; A_box(g, hx, ty - 6, hw, ts + 30, "HISTORY · 6 s", "IN ── OUT ── GR ──");
    const N = COMP.inp.length, sx = hw / N; for (let i = 0; i < N; i++) { const ih = COMP.inp[i] * (ts - 10), oh = Math.max(0, ih - (COMP.gr[i] / 40) * (ts - 10)); g.fillStyle = "#262626"; g.fillRect(hx + 4 + i * sx, ty + 8 + ts - ih, Math.max(1, sx - 0.5), ih - oh); g.fillStyle = "#7a7a7a"; g.fillRect(hx + 4 + i * sx, ty + 8 + ts - oh, Math.max(1, sx - 0.5), oh); }
    line(g, COMP.gr.map((v, i) => [hx + 4 + i * sx, ty + 8 + (v / 12) * ts * 0.5])); g.strokeStyle = TA.neon; g.stroke(); g.fillStyle = TA.hot; g.fillRect(hx + 2, ty + 8 + ts * (18 / 40), hw - 4, 1); T(g, "THR −18.0", hx + hw - 8, ty + 4 + ts * (18 / 40), TA.hot, FA(9), { a: "right" });
    const fx = w - 290; A_box(g, fx, ty - 6, 280, ts + 30, "PARAMS", "");
    [["THRESHOLD", "−18.0", "dB", 0.55, true], ["RATIO", "4.00", ":1", 0.4], ["KNEE", "6.0", "dB", 0.3], ["ATTACK", "3.00", "ms", 0.2], ["RELEASE", "80", "ms", 0.45], ["LOOKAHEAD", "0.0", "ms", 0], ["MAKEUP", "+4.5", "dB", 0.6], ["MIX", "100", "%", 1], ["SC FILTER", "HP 80", "Hz", 0.3], ["SC SOURCE", "KICK", "", null]].forEach(([l, v, u, vv, f], i) => A_field(g, fx + 10, ty + 10 + i * 20, 260, l, v, u, { lw: 90, v: vv, focus: f }));
    T(g, "GR NOW  −6.2 dB   MAX −9.8   AVG −3.4", fx + 10, ty + 230, TA.neon, FA(10, 700));
    for (let i = 0; i < 40; i++) { const on = i < 12; g.fillStyle = on ? TA.neon : "#161616"; g.fillRect(fx + 10 + i * 6.5, ty + 240, 5, 10); }
    A_field(g, 10, h - 28, 200, "INPUT", "0.0", "dB", { lw: 50, v: 0.5 }); A_field(g, 220, h - 28, 200, "OUTPUT", "0.0", "dB", { lw: 50, v: 0.5 }); }
  function A_tune(g, w, h) { A_editorFrame(g, w, h, "TUNE", "VOX › 03 TUNE · pYIN · KEY C MAJOR · HARD · NOTES 6 · AVG DEV 28¢");
    const px = 60, py = 34, pw = w - 380, ph = h - 90, lo = 61.5, hi = 71.5, rh = ph / (hi - lo), ny = (n) => py + ph - (n - lo) * rh, tx = (i) => px + (i / 210) * pw;
    A_box(g, px - 50, py - 6, pw + 60, ph + 20, "PITCH", "SNAP C MAJOR");
    for (let n = 62; n <= 71; n++) { const y = ny(n) - rh / 2, inS = [0, 2, 4, 5, 7, 9, 11].includes(n % 12); g.fillStyle = inS ? "#0c0c0c" : TA.bg; g.fillRect(px, y, pw, rh); g.fillStyle = "#1a1a1a"; g.fillRect(px, Math.round(y), pw, 1); T(g, NN[n % 12] + Math.floor(n / 12 - 1), px - 6, y + rh / 2 + 3, inS ? TA.text : TA.dim, FA(9), { a: "right" }); }
    NOTES.forEach(([a, b, n], k) => { g.strokeStyle = k === 3 ? TA.neon : "#444"; g.strokeRect(Math.round(tx(a)) + 0.5, Math.round(ny(n) - rh / 2 + 2) + 0.5, tx(b) - tx(a), rh - 4); T(g, NN[n % 12] + "4  " + ["+32", "−28", "+22", "−35", "+27", "−20"][k] + "¢", tx(a) + 4, ny(n) - rh / 2 + 13, k === 3 ? TA.neon : TA.dim, FA(9)); });
    const seg = (arr) => { const o = []; let c = []; arr.forEach((q) => { if (!q) { if (c.length) o.push(c); c = []; } else c.push([tx(q[0]), ny(q[1])]); }); return o; };
    seg(PITCH.raw).forEach((s) => { line(g, s); g.strokeStyle = "#6a6a6a"; g.lineWidth = 1; g.stroke(); }); seg(PITCH.cor).forEach((s) => { line(g, s); g.strokeStyle = TA.neon; g.lineWidth = 1.2; g.stroke(); });
    g.fillStyle = TA.text; g.fillRect(tx(118), py, 1, ph);
    const fx = w - 300; A_box(g, fx, py - 6, 290, 230, "NOTES", "");
    T(g, "#  NOTE  START  LEN   DEV    FIX", fx + 10, py + 12, TA.dim, FA(10)); NOTES.forEach(([a, b, n], k) => { const yy = py + 30 + k * 16; if (k === 3) { g.fillStyle = TA.neon; g.fillRect(fx + 4, yy - 12, 282, 15); } T(g, `${k + 1}  ${(NN[n % 12] + "4").padEnd(4)}  ${(a / 26).toFixed(2).padStart(5)} ${((b - a) / 26).toFixed(2).padStart(5)}  ${["+32", "−28", "+22", "−35", "+27", "−20"][k].padStart(4)}¢  100%`, fx + 10, yy, k === 3 ? TA.inv : TA.text, FA(10)); });
    A_box(g, fx, py + 234, 290, 170, "CORRECTION", "");
    [["RETUNE", "0", "ms", 0.02, true], ["HUMANIZE", "30", "%", 0.3], ["VIBRATO", "25", "%", 0.25], ["FORMANT", "+0.0", "st", 0.5], ["MIX", "100", "%", 1], ["KEY", "C MAJ", "", null]].forEach(([l, v, u, vv, f], i) => A_field(g, fx + 10, py + 248 + i * 20, 270, l, v, u, { lw: 80, v: vv, focus: f })); }
  function A_shaper(g, w, h) { A_editorFrame(g, w, h, "SHAPER", "VOX › SHAPER · LANE VOLUME · 1 BAR · SYNC · 14 POINTS · SMOOTH 2 ms");
    const px = 50, py = 50, pw = w - 380, ph = h - 120; A_box(g, px - 40, py - 22, pw + 50, ph + 44, "CURVE", "VOL │ PAN │ FILTER │ TIME"); A_dots(g, px, py, pw, ph, 8);
    for (let i = 0; i <= 32; i++) { g.fillStyle = i % 8 ? "#141414" : "#2a2a2a"; g.fillRect(Math.round(px + (i / 32) * pw), py, 1, ph); if (i % 8 === 0) T(g, "1." + (i / 8 + 1), px + (i / 32) * pw + 2, py + ph + 12, TA.dim, FA(9)); }
    for (let i = 0; i < pw; i += 2) { const a = (0.55 + 0.3 * n1(i * 0.2, 4)) * sval(i / pw) * ph * 0.45; g.fillStyle = "#2c2c2c"; g.fillRect(px + i, py + ph / 2 - a, 1, a * 2); }
    line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph - sval(k / pw) * ph])); g.strokeStyle = TA.neon; g.lineWidth = 1.2; g.stroke();
    SPTS.forEach(([x, y], i) => { const hx = px + x * pw, hy = py + ph - y * ph; g.fillStyle = i === 9 ? TA.neon : TA.bg; g.fillRect(hx - 3, hy - 3, 7, 7); g.strokeStyle = TA.neon; g.strokeRect(hx - 2.5, hy - 2.5, 6, 6); });
    g.fillStyle = TA.text; g.fillRect(px + 0.6 * pw, py, 1, ph); T(g, "▸ 0.62", px + 0.6 * pw + 4, py + 12, TA.text, FA(9));
    const fx = w - 300; A_box(g, fx, py - 22, 290, ph + 44, "POINTS", "");
    T(g, "#   X       Y      BEND  SHAPE", fx + 10, py - 4, TA.dim, FA(10)); SPTS.forEach(([x, y], i) => { const yy = py + 14 + i * 15; if (i === 9) { g.fillStyle = TA.neon; g.fillRect(fx + 4, yy - 11, 282, 14); } T(g, `${String(i + 1).padStart(2)}  ${x.toFixed(3)}   ${y.toFixed(2)}   ${(SB[i - 1] || 0).toFixed(2)}  ${SB[i - 1] ? "POW" : "LIN"}`, fx + 10, yy, i === 9 ? TA.inv : TA.text, FA(10)); });
    A_field(g, 10, h - 28, 180, "DEPTH", "80", "%", { lw: 50, v: 0.8 }); A_field(g, 200, h - 28, 180, "PHASE", "0", "°", { lw: 50, v: 0 }); A_field(g, 390, h - 28, 200, "RATE", "1 BAR", "", { lw: 40 }); A_field(g, 600, h - 28, 200, "GRID", "1/32", "", { lw: 40 }); }

  // ============================ LOOK B · FIELD ============================
  // Airy, big type, borderless floating colour fields; data as filled terrain; huge numbers;
  // controls are fat sliders and big tappable numbers. Light-on-dark: neon fields, black ink.
  const TB = { bg: "#0e0e0f", text: "#f2f2ee", dim: "#77777a", ink: "#0e0e0f", eq: "#22e3ff", comp: "#ff6a1f", tune: "#ff3ec8", shaper: "#e8ff2a", track: ["#ff6a1f", "#22e3ff", "#ff3ec8", "#8f7bff", "#e8ff2a"] };
  const FB = (s, w) => `${w || 800} ${s}px 'Avenir Next', 'Helvetica Neue', Arial, sans-serif`;
  const FBc = (s, w) => `${w || 700} ${s}px 'Avenir Next Condensed', 'Avenir Next', Arial, sans-serif`;
  function B_card(g, x, y, w, h, col, r) { g.beginPath(); g.roundRect(x, y, w, h, r == null ? 22 : r); g.fillStyle = col; g.fill(); }
  function B_slider(g, x, y, w, v, label, val, col, ink) { T(g, label, x, y, ink, FB(13, 700), { t: 1 }); T(g, val, x + w, y, ink, FB(13, 800), { a: "right" }); g.beginPath(); g.roundRect(x, y + 8, w, 14, 7); g.fillStyle = A(ink, 0.18); g.fill(); g.beginPath(); g.roundRect(x, y + 8, Math.max(14, w * v), 14, 7); g.fillStyle = ink; g.fill(); g.beginPath(); g.arc(x + Math.max(7, w * v - 7), y + 15, 11, 0, 7); g.fillStyle = col; g.fill(); g.lineWidth = 4; g.strokeStyle = ink; g.stroke(); }
  function B_terrain(g, x, y, w, h, s, col, mirror) { g.beginPath(); g.moveTo(x, y + h / 2); for (let i = 0; i <= w; i += 2) g.lineTo(x + i, y + h / 2 - wav(i * 0.4, s) * h * 0.48); for (let i = w; i >= 0; i -= 2) g.lineTo(x + i, y + h / 2 + wav(i * 0.4, s) * h * 0.48 * (mirror ? 1 : 0.0)); g.closePath(); g.fillStyle = col; g.fill(); }
  function B_top(g, w) { T(g, "3daw", 36, 52, TB.text, FB(30, 800)); g.beginPath(); g.arc(196, 42, 22, 0, 7); g.fillStyle = TB.shaper; g.fill(); g.beginPath(); g.moveTo(189, 31); g.lineTo(206, 42); g.lineTo(189, 53); g.fillStyle = TB.ink; g.fill();
    g.beginPath(); g.arc(250, 42, 22, 0, 7); g.strokeStyle = TB.text; g.lineWidth = 3; g.stroke(); g.fillStyle = TB.text; g.fillRect(242, 34, 16, 16); g.beginPath(); g.arc(304, 42, 22, 0, 7); g.strokeStyle = "#ff3b30"; g.stroke(); g.beginPath(); g.arc(304, 42, 9, 0, 7); g.fillStyle = "#ff3b30"; g.fill();
    T(g, "33.2.4", 360, 60, TB.text, FB(44, 800)); T(g, "bar · beat · 16th", 362, 76, TB.dim, FB(11, 600)); T(g, "124", 560, 60, TB.text, FB(44, 800)); T(g, "bpm", 646, 60, TB.dim, FB(16, 700)); T(g, "4/4", 710, 60, TB.dim, FB(26, 700));
    T(g, "cpu 12%   ·   3 peers   ·   mcp", w - 220, 50, TB.dim, FB(13, 600), { a: "right" }); B_card(g, w - 190, 26, 150, 34, TB.text, 17); T(g, "⌘K  search", w - 115, 49, TB.ink, FB(14, 800), { a: "center" }); }
  function B_arr(g, x, y, w, h) { const th = (h - 30) / TRACKS.length, hx = 170, cw = (w - hx) / 32;
    for (let b = 0; b <= 8; b++) T(g, String(33 + b), x + hx + b * 4 * cw, y + 12, TB.dim, FB(12, 700));
    TRACKS.forEach((t, i) => { const yy = y + 24 + i * th, c = TB.track[i]; T(g, t.n.toLowerCase(), x, yy + th / 2 + 2, i === 2 ? c : TB.text, FB(22, 800)); T(g, t.vol + " dB · take " + t.pl, x, yy + th / 2 + 20, TB.dim, FB(11, 600));
      t.clips.forEach(([s0, len, link], k) => { const cx = x + hx + s0 * cw + 3, cwd = len * cw - 6; B_terrain(g, cx, yy + 6, cwd, th - 12, i * 3 + (link ? 0 : k), A(c, link ? 0.95 : 0.75), true);
        if (link) { g.beginPath(); g.arc(cx + 14, yy + 18, 11, 0, 7); g.fillStyle = TB.text; g.fill(); T(g, link, cx + 14, yy + 23, TB.ink, FB(13, 800), { a: "center" }); } });
      if (t.pl !== "1/1") { g.fillStyle = A(c, 0.12); g.beginPath(); g.roundRect(x + hx, yy + th - 8, w - hx, 5, 3); g.fill(); } });
    g.fillStyle = TB.text; g.fillRect(x + hx + 13.5 * cw, y + 18, 2, h - 20); }
  function B_rackCard(g, x, y, w, h, kind) { const col = TB[kind], ink = TB.ink; B_card(g, x, y, w, h, col);
    T(g, kind === "eq" ? "eq" : "compressor", x + 24, y + 38, ink, FB(24, 800)); T(g, kind === "eq" ? "vox · 6 bands" : "vox · sidechain kick", x + 24, y + 58, A(ink, 0.6), FB(12, 700));
    const px = x + 24, pw = w * 0.55, py = y + 74, ph = h - 96;
    if (kind === "eq") { g.beginPath(); g.moveTo(px, py + ph); for (let k = 0; k <= pw; k += 2) g.lineTo(px + k, py + ph - ((spec(XL(px + k, px, pw)) + eq(XL(px + k, px, pw)) + 80) / 80) * ph); g.lineTo(px + pw, py + ph); g.closePath(); g.fillStyle = A(ink, 0.85); g.fill();
      line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph * 0.4 - eq(XL(px + k, px, pw)) * (ph / 30)])); g.strokeStyle = "#ffffff"; g.lineWidth = 4; g.stroke(); T(g, "−4.5", x + w - 24, y + h - 50, ink, FB(58, 800), { a: "right" }); T(g, "dB at 380 Hz", x + w - 24, y + h - 26, ink, FB(13, 700), { a: "right" }); }
    else { g.beginPath(); g.moveTo(px, py); COMP.gr.slice(0, 200).forEach((v, k) => g.lineTo(px + (k / 200) * pw, py + (v / 12) * ph)); g.lineTo(px + pw, py); g.closePath(); g.fillStyle = ink; g.fill(); T(g, "−6.2", x + w - 24, y + h - 50, ink, FB(58, 800), { a: "right" }); T(g, "dB gain reduction", x + w - 24, y + h - 26, ink, FB(13, 700), { a: "right" }); } }
  function B_workspace(g, w, h) { g.fillStyle = TB.bg; g.fillRect(0, 0, w, h); B_top(g, w);
    // browser as floating list, no box
    T(g, "browse", 36, 130, TB.dim, FB(13, 700), { t: 2 }); BROWSER.forEach((b, i) => T(g, b.toLowerCase(), 36, 162 + i * 30, i === 2 ? TB.tune : TB.text, FB(19, i === 2 ? 800 : 600)));
    B_arr(g, 250, 116, w - 290, h - 470);
    B_rackCard(g, 250, h - 330, 430, 300, "eq"); B_rackCard(g, 700, h - 330, 430, 300, "comp");
    // detached floating tune card (offset, shadow)
    g.save(); g.shadowColor = "rgba(0,0,0,0.6)"; g.shadowBlur = 40; g.shadowOffsetY = 18; B_card(g, w - 420, h - 345, 380, 315, TB.tune); g.restore();
    T(g, "tune", w - 396, h - 308, TB.ink, FB(24, 800)); T(g, "detached window ⇲", w - 64, h - 308, TB.ink, FB(12, 700), { a: "right" });
    T(g, "A4", w - 396, h - 215, TB.ink, FB(80, 800)); T(g, "−35¢ → 0¢", w - 396, h - 188, TB.ink, FB(20, 800)); B_slider(g, w - 396, h - 160, 330, 0.03, "retune", "0 ms", TB.tune, TB.ink); B_slider(g, w - 396, h - 110, 330, 0.3, "humanize", "30 %", TB.tune, TB.ink); }
  function B_editor(g, w, h, kind, title, sub) { g.fillStyle = TB.bg; g.fillRect(0, 0, w, h); B_card(g, 20, 20, w - 40, h - 40, TB[kind], 28);
    T(g, title, 60, 92, TB.ink, FB(56, 800)); T(g, sub, 62, 118, A(TB.ink, 0.6), FB(15, 700)); T(g, "⇱ detach    ⤢ full    ✕", w - 60, 70, TB.ink, FB(15, 700), { a: "right" }); }
  function B_eq(g, w, h) { B_editor(g, w, h, "eq", "eq", "vox · 6 of 8 bands · zero latency"); const ink = TB.ink, px = 60, py = 150, pw = w - 520, ph = h - 260;
    g.beginPath(); g.moveTo(px, py + ph); for (let k = 0; k <= pw; k += 2) g.lineTo(px + k, py + ph - ((spec(XL(px + k, px, pw)) + eq(XL(px + k, px, pw)) + 90) / 90) * ph); g.lineTo(px + pw, py + ph); g.closePath(); g.fillStyle = A(ink, 0.9); g.fill();
    g.beginPath(); g.moveTo(px, py + ph); for (let k = 0; k <= pw; k += 2) g.lineTo(px + k, py + ph - ((spec(XL(px + k, px, pw), 3) + 90) / 90) * ph - 6); g.lineTo(px + pw, py + ph); g.closePath(); g.fillStyle = A(ink, 0.18); g.fill();
    line(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph * 0.38 - eq(XL(px + k, px, pw)) * (ph / 34)])); g.strokeStyle = "#ffffff"; g.lineWidth = 6; g.lineJoin = "round"; g.stroke();
    BANDS.forEach((b, i) => { if (b.t === "hp") return; const hx = LX(b.f, px, pw), hy = py + ph * 0.38 - b.g * (ph / 34), r = i === SEL ? 24 : 16; g.beginPath(); g.arc(hx, hy, r, 0, 7); g.fillStyle = i === SEL ? "#ffffff" : ink; g.fill(); T(g, String(b.i), hx, hy + (i === SEL ? 7 : 5), i === SEL ? ink : TB.eq, FB(i === SEL ? 20 : 14, 800), { a: "center" }); });
    [100, 1000, 10000].forEach((f) => T(g, f >= 1000 ? f / 1000 + "k" : String(f), LX(f, px, pw), py + ph + 30, A(ink, 0.6), FB(15, 800), { a: "center" }));
    const rx = w - 420; T(g, "band 3 · bell", rx, 190, ink, FB(18, 800)); T(g, "380", rx, 290, ink, FB(96, 800)); T(g, "Hz", rx + TW(g, "380", FB(96, 800)) + 8, 290, ink, FB(24, 800)); T(g, "−4.5", rx, 390, ink, FB(96, 800)); T(g, "dB", rx + TW(g, "−4.5", FB(96, 800)) + 8, 390, ink, FB(24, 800));
    B_slider(g, rx, 440, 340, 0.35, "q  1.40", "narrow ↔ wide", TB.eq, ink); B_slider(g, rx, 500, 340, 0.5, "output", "0.0 dB", TB.eq, ink); B_slider(g, rx, 560, 340, 1, "mix", "100 %", TB.eq, ink);
    ["bell", "shelf", "cut", "notch"].forEach((s, i) => { B_card(g, rx + i * 86, 610, 78, 40, i === 0 ? ink : A(ink, 0.12), 20); T(g, s, rx + i * 86 + 39, 636, i === 0 ? TB.eq : ink, FB(15, 800), { a: "center" }); }); }
  function B_comp(g, w, h) { B_editor(g, w, h, "comp", "compressor", "vox · sidechain kick · rms"); const ink = TB.ink, px = 60, py = 150, pw = w - 520, ph = h - 260;
    g.beginPath(); g.moveTo(px, py + ph); COMP.inp.forEach((v, i) => g.lineTo(px + (i / COMP.inp.length) * pw, py + ph - v * ph * 0.9)); g.lineTo(px + pw, py + ph); g.closePath(); g.fillStyle = A(ink, 0.25); g.fill();
    g.beginPath(); g.moveTo(px, py + ph); COMP.inp.forEach((v, i) => g.lineTo(px + (i / COMP.inp.length) * pw, py + ph - Math.max(0, v - COMP.gr[i] / 40) * ph * 0.9)); g.lineTo(px + pw, py + ph); g.closePath(); g.fillStyle = A(ink, 0.85); g.fill();
    g.beginPath(); g.moveTo(px, py); COMP.gr.forEach((v, i) => g.lineTo(px + (i / COMP.gr.length) * pw, py + (v / 12) * ph * 0.45)); g.lineTo(px + pw, py); g.closePath(); g.fillStyle = "#ffffff"; g.fill();
    g.fillStyle = ink; g.fillRect(px, py + ph * 0.1 + ph * 0.9 * (18 / 40), pw, 3); T(g, "threshold −18", px + pw, py + ph * 0.1 + ph * 0.9 * (18 / 40) - 10, ink, FB(14, 800), { a: "right" });
    const rx = w - 420; T(g, "gain reduction", rx, 190, ink, FB(18, 800)); T(g, "−6.2", rx, 300, ink, FB(110, 800)); T(g, "dB", rx + 270, 300, ink, FB(26, 800));
    // transfer as filled shape
    const tx = rx + 230, ty = 330, ts = 120; g.beginPath(); g.moveTo(tx, ty + ts); for (let i = 0; i <= 60; i++) g.lineTo(tx + (i / 60) * ts, ty + ts - ((cmap(-60 + i) + 60) / 60) * ts); g.lineTo(tx + ts, ty + ts); g.closePath(); g.fillStyle = ink; g.fill(); T(g, "4 : 1", rx, 380, ink, FB(54, 800)); T(g, "ratio", rx, 404, A(ink, 0.6), FB(15, 800));
    B_slider(g, rx, 470, 340, 0.55, "threshold", "−18 dB", TB.comp, ink); B_slider(g, rx, 530, 340, 0.2, "attack", "3 ms", TB.comp, ink); B_slider(g, rx, 590, 340, 0.45, "release", "80 ms", TB.comp, ink); }
  function B_tune(g, w, h) { B_editor(g, w, h, "tune", "tune", "vox · c major · hard"); const ink = TB.ink, px = 60, py = 150, pw = w - 520, ph = h - 230, lo = 61.5, hi = 71.5, rh = ph / (hi - lo), ny = (n) => py + ph - (n - lo) * rh, tx = (i) => px + (i / 210) * pw;
    for (let n = 62; n <= 71; n++) if ([0, 2, 4, 5, 7, 9, 11].includes(n % 12)) { T(g, NN[n % 12].toLowerCase(), px - 8, ny(n) + 6, A(ink, 0.55), FB(16, 800), { a: "right" }); }
    NOTES.forEach(([a, b, n], k) => { g.beginPath(); g.roundRect(tx(a), ny(n) - rh / 2 + 3, tx(b) - tx(a), rh - 6, (rh - 6) / 2); g.fillStyle = k === 3 ? "#ffffff" : ink; g.fill(); T(g, NN[n % 12].toLowerCase() + (k === 3 ? "  −35¢" : ""), tx(a) + 6, ny(n) - rh / 2 - 2, ink, FB(15, 800)); });
    const seg = (arr) => { const o = []; let c = []; arr.forEach((q) => { if (!q) { if (c.length) o.push(c); c = []; } else c.push([tx(q[0]), ny(q[1])]); }); return o; };
    seg(PITCH.raw).forEach((s) => { line(g, s); g.strokeStyle = A(ink, 0.45); g.lineWidth = 3; g.stroke(); }); seg(PITCH.cor).forEach((s) => { line(g, s); g.strokeStyle = "#ffffff"; g.lineWidth = 5; g.lineJoin = "round"; g.stroke(); });
    const rx = w - 420; T(g, "note 4", rx, 190, ink, FB(18, 800)); T(g, "A4", rx, 300, ink, FB(110, 800)); T(g, "−35¢ → 0¢", rx, 340, ink, FB(28, 800));
    B_slider(g, rx, 400, 340, 0.03, "retune", "0 ms", TB.tune, ink); B_slider(g, rx, 460, 340, 0.3, "humanize", "30 %", TB.tune, ink); B_slider(g, rx, 520, 340, 0.5, "formant", "0 st", TB.tune, ink);
    ["c", "d", "e", "f", "g", "a", "b"].forEach((s, i) => { g.beginPath(); g.arc(rx + 22 + i * 48, 610, 20, 0, 7); g.fillStyle = ink; g.fill(); T(g, s, rx + 22 + i * 48, 616, TB.tune, FB(16, 800), { a: "center" }); }); }
  function B_shaper(g, w, h) { B_editor(g, w, h, "shaper", "shaper", "vox · volume · 1 bar"); const ink = TB.ink, px = 60, py = 160, pw = w - 520, ph = h - 260;
    ["volume", "pan", "filter", "time"].forEach((s, i) => { B_card(g, px + i * 110, py - 10, 100, 36, i === 0 ? ink : A(ink, 0.12), 18); T(g, s, px + i * 110 + 50, py + 14, i === 0 ? TB.shaper : ink, FB(15, 800), { a: "center" }); });
    const cy = py + 50, chh = ph - 50; g.beginPath(); g.moveTo(px, cy + chh); for (let k = 0; k <= pw; k++) g.lineTo(px + k, cy + chh - sval(k / pw) * chh); g.lineTo(px + pw, cy + chh); g.closePath(); g.fillStyle = ink; g.fill();
    for (let i = 0; i < pw; i += 3) { const a = (0.5 + 0.3 * n1(i * 0.15, 4)) * sval(i / pw) * chh * 0.4; g.fillStyle = A(TB.shaper, 0.45); g.fillRect(px + i, cy + chh - chh * 0.45 - a, 2, a * 2); }
    SPTS.forEach(([x, y], i) => { g.beginPath(); g.arc(px + x * pw, cy + chh - y * chh, i === 9 ? 12 : 7, 0, 7); g.fillStyle = i === 9 ? "#ffffff" : TB.shaper; g.fill(); g.lineWidth = 3; g.strokeStyle = ink; g.stroke(); });
    const rx = w - 420; T(g, "depth", rx, 190, ink, FB(18, 800)); T(g, "80%", rx, 300, ink, FB(110, 800)); T(g, "1 bar", rx, 380, ink, FB(54, 800)); T(g, "synced · 14 points", rx, 406, A(ink, 0.6), FB(15, 800));
    B_slider(g, rx, 470, 340, 0.2, "smooth", "2 ms", TB.shaper, ink); B_slider(g, rx, 530, 340, 0.5, "phase", "0°", TB.shaper, ink); }

  // ============================ LOOK C · CONSOLE ============================
  // Framed instrument modules: heavy chamfered frames with notches and screws, per-tool neon,
  // LED cells and 7-segment readouts, big glowing dials with tick rings, dotted glowing curves.
  const TC = { bg: "#03060c", plate: "#0a111c", plate2: "#0e1724", edge: "#1f2d40", text: "#d6e4f2", dim: "#5d7187", eq: "#00e5ff", comp: "#ff8a00", tune: "#ff2bd6", shaper: "#b6ff00", track: ["#ff8a00", "#00e5ff", "#ff2bd6", "#8f6bff", "#b6ff00"] };
  const FC = (s, w) => `${w || 700} ${s}px 'DIN Alternate', 'DIN Condensed', 'Avenir Next Condensed', Arial, sans-serif`;
  function C_frame(g, x, y, w, h, col, title, code) { const k = 16; // heavy chamfered module frame
    poly(g, [[x + k, y], [x + w - k * 2, y], [x + w - k, y + k], [x + w, y + k], [x + w, y + h - k], [x + w - k, y + h], [x + k, y + h], [x, y + h - k], [x, y + k]]); g.fillStyle = TC.plate; g.fill(); g.lineWidth = 3; g.strokeStyle = A(col, 0.55); g.stroke();
    poly(g, [[x + k + 4, y + 5], [x + w - k * 2 - 2, y + 5], [x + w - k - 2, y + k + 3], [x + w - 5, y + k + 3], [x + w - 5, y + h - k - 2], [x + w - k - 2, y + h - 5], [x + k + 2, y + h - 5], [x + 5, y + h - k - 2], [x + 5, y + k + 2]]); g.lineWidth = 1; g.strokeStyle = TC.edge; g.stroke();
    [[x + 12, y + h - 12], [x + w - 12, y + 26], [x + w - 12, y + h - 12]].forEach(([sx, sy]) => { g.beginPath(); g.arc(sx, sy, 3, 0, 7); g.fillStyle = TC.edge; g.fill(); g.fillStyle = TC.plate; g.fillRect(sx - 2, sy - 0.5, 4, 1); });
    if (title) { poly(g, [[x + k, y], [x + k + 150, y], [x + k + 136, y + 24], [x + k, y + 24]]); g.fillStyle = col; g.fill(); T(g, title, x + k + 10, y + 17, TC.bg, FC(15, 700), { t: 2 }); if (code) T(g, code, x + k + 160, y + 17, A(col, 0.85), FC(13, 700), { t: 2 }); } }
  function C_seg(g, s, x, y, hh, col, off) { // 7-segment digits
    const SEG = { 0: "abcdef", 1: "bc", 2: "abged", 3: "abgcd", 4: "fgbc", 5: "afgcd", 6: "afgedc", 7: "abc", 8: "abcdefg", 9: "abcdfg", "-": "g", " ": "", "−": "g" };
    const ww = hh * 0.5, t = Math.max(2, hh * 0.11); let cx = x;
    for (const ch of s) { if (ch === "." || ch === ":") { g.fillStyle = col; g.fillRect(cx - t * 0.2, y + hh - t, t, t); if (ch === ":") g.fillRect(cx - t * 0.2, y + hh * 0.35, t, t); cx += t * 1.6; continue; }
      const on = SEG[ch] || ""; const segs = { a: [cx + t, y, ww - 2 * t, t], b: [cx + ww - t, y + t, t, hh / 2 - 1.5 * t], c: [cx + ww - t, y + hh / 2 + t / 2, t, hh / 2 - 1.5 * t], d: [cx + t, y + hh - t, ww - 2 * t, t], e: [cx, y + hh / 2 + t / 2, t, hh / 2 - 1.5 * t], f: [cx, y + t, t, hh / 2 - 1.5 * t], g: [cx + t, y + hh / 2 - t / 2, ww - 2 * t, t] };
      for (const k in segs) { const [sx, sy, sw, sh] = segs[k]; g.fillStyle = on.includes(k) ? col : off; g.fillRect(sx, sy, sw, sh); }
      cx += ww + t * 1.4; } return cx - x; }
  function C_dial(g, cx, cy, r, v, col, label, val, o) { o = o || {}; const a0 = Math.PI * 0.75, a1 = Math.PI * 2.25, av = a0 + (a1 - a0) * v, from = o.bi ? (a0 + a1) / 2 : a0;
    for (let k = 0; k <= 30; k++) { const a = a0 + (a1 - a0) * (k / 30), lit = o.bi ? (a >= Math.min(from, av) && a <= Math.max(from, av)) : a <= av; g.beginPath(); g.moveTo(cx + Math.cos(a) * (r + 6), cy + Math.sin(a) * (r + 6)); g.lineTo(cx + Math.cos(a) * (r + (k % 5 ? 11 : 15)), cy + Math.sin(a) * (r + (k % 5 ? 11 : 15))); g.strokeStyle = lit ? col : TC.edge; g.lineWidth = 2; g.stroke(); }
    g.beginPath(); g.arc(cx, cy, r, 0, 7); const gr = g.createRadialGradient(cx - r * 0.3, cy - r * 0.3, 1, cx, cy, r); gr.addColorStop(0, "#1c2a3c"); gr.addColorStop(1, "#070c14"); g.fillStyle = gr; g.fill(); g.lineWidth = 2; g.strokeStyle = TC.edge; g.stroke();
    glow(g, col, 14, () => { g.beginPath(); g.arc(cx, cy, r - 5, Math.min(from, av), Math.max(from, av)); g.strokeStyle = col; g.lineWidth = 4; g.lineCap = "round"; g.stroke(); });
    g.beginPath(); g.moveTo(cx + Math.cos(av) * r * 0.2, cy + Math.sin(av) * r * 0.2); g.lineTo(cx + Math.cos(av) * (r - 10), cy + Math.sin(av) * (r - 10)); g.strokeStyle = TC.text; g.lineWidth = 3; g.stroke();
    if (o.focus) { g.beginPath(); g.arc(cx, cy, r + 20, 0, 7); g.strokeStyle = "#ffffff"; g.lineWidth = 1.5; g.setLineDash([4, 4]); g.stroke(); g.setLineDash([]); }
    T(g, label, cx, cy + r + 32, TC.dim, FC(12, 700), { a: "center", t: 2 }); T(g, val, cx, cy + r + 50, TC.text, FC(16, 700), { a: "center" }); }
  function C_cells(g, x, y, w, h, cols, rows, lv, col) { const cw = w / cols, ch = h / rows; for (let i = 0; i < cols; i++) for (let j = 0; j < rows; j++) { const on = j < lv(i) * rows; g.fillStyle = on ? (j > rows * 0.85 ? "#ff3b3b" : col) : A(col, 0.06); g.fillRect(x + i * cw + 1, y + h - (j + 1) * ch + 1, cw - 2, ch - 2); } }
  function C_dotcurve(g, pts, col, step) { glow(g, col, 10, () => { g.fillStyle = col; for (let i = 0; i < pts.length; i += step) { g.beginPath(); g.arc(pts[i][0], pts[i][1], 2.2, 0, 7); g.fill(); } }); }
  function C_top(g, w) { C_frame(g, 8, 8, w - 16, 74, TC.eq, "3DAW", "CONSOLE · SET 07");
    ["▶", "■", "●"].forEach((s, i) => { const x = 220 + i * 58; poly(g, [[x + 6, 30], [x + 48, 30], [x + 54, 36], [x + 54, 66], [x + 48, 72], [x + 6, 72], [x, 66], [x, 36]]); g.fillStyle = i === 0 ? A(TC.shaper, 0.18) : TC.plate2; g.fill(); g.strokeStyle = i === 0 ? TC.shaper : i === 2 ? "#ff3b3b" : TC.edge; g.lineWidth = 2; g.stroke(); T(g, s, x + 27, 59, i === 0 ? TC.shaper : i === 2 ? "#ff3b3b" : TC.text, FC(22), { a: "center" }); });
    T(g, "POSITION", 420, 34, TC.dim, FC(11), { t: 2 }); glow(g, TC.eq, 10, () => C_seg(g, "033.2.4", 420, 40, 30, TC.eq, "transparent")); C_seg(g, "888.8.8", 420, 40, 30, "transparent", A(TC.eq, 0.06));
    T(g, "TEMPO", 640, 34, TC.dim, FC(11), { t: 2 }); glow(g, TC.comp, 10, () => C_seg(g, "124.00", 640, 40, 30, TC.comp, A(TC.comp, 0.06)));
    T(g, "CPU", 860, 34, TC.dim, FC(11), { t: 2 }); C_cells(g, 860, 42, 120, 26, 16, 1, (i) => (i < 3 ? 1 : 0), TC.shaper); T(g, "PEERS 3 · MCP ON · 48 kHz", 1000, 62, TC.text, FC(14), { t: 1 });
    poly(g, [[w - 150, 30], [w - 34, 30], [w - 26, 38], [w - 26, 66], [w - 34, 72], [w - 150, 72], [w - 158, 64], [w - 158, 38]]); g.strokeStyle = TC.eq; g.lineWidth = 2; g.stroke(); T(g, "⌘K  COMMAND", w - 92, 57, TC.eq, FC(15), { a: "center", t: 2 }); }
  function C_arr(g, x, y, w, h) { C_frame(g, x, y, w, h, TC.text, "ARRANGE", "BARS 33–41 · LINKED: A B C");
    const hx = 170, ty = y + 40, th = (h - 56) / TRACKS.length, cw = (w - hx - 20) / 32;
    TRACKS.forEach((t, i) => { const yy = ty + i * th, c = TC.track[i]; poly(g, [[x + 16, yy + 4], [x + hx - 14, yy + 4], [x + hx - 6, yy + 12], [x + hx - 6, yy + th - 4], [x + 16, yy + th - 4]]); g.fillStyle = TC.plate2; g.fill(); g.fillStyle = c; g.fillRect(x + 16, yy + 4, 5, th - 8);
      T(g, t.n, x + 30, yy + 24, c, FC(17), { t: 2 }); T(g, t.vol + " dB   PL " + t.pl, x + 30, yy + 42, TC.dim, FC(12), { t: 1 });
      t.clips.forEach(([s0, len, link], k) => { const cx = x + hx + s0 * cw + 2, cwd = len * cw - 4; g.fillStyle = A(c, 0.08); g.fillRect(cx, yy + 4, cwd, th - 8); g.strokeStyle = A(c, link ? 0.9 : 0.35); g.lineWidth = link ? 1.5 : 1; g.strokeRect(cx + 0.5, yy + 4.5, cwd - 1, th - 9);
        const cols = Math.floor(cwd / 5); for (let q = 0; q < cols; q++) { const a = wav(q * 1.2, i * 3 + (link ? 0 : k)), n = Math.round(a * 6); for (let j = -n; j <= n; j++) { g.fillStyle = A(c, Math.abs(j) === n ? 0.95 : 0.45); g.fillRect(cx + 2 + q * 5, yy + th / 2 + j * 4 - 1.5, 3, 3); } }
        if (link) { poly(g, [[cx, yy + 4], [cx + 30, yy + 4], [cx + 24, yy + 18], [cx, yy + 18]]); g.fillStyle = c; g.fill(); T(g, "⛓" + link, cx + 3, yy + 16, TC.bg, FC(12), { t: 1 }); } }); });
    const ph = x + hx + 13.5 * cw; glow(g, "#ffffff", 8, () => { g.fillStyle = "#ffffff"; g.fillRect(ph, y + 30, 2, h - 44); }); }
  function C_rackEq(g, x, y, w, h) { C_frame(g, x, y, w, h, TC.eq, "01 EQ", "VOX"); const px = x + 20, py = y + 36, pw = w * 0.56, ph = h - 56;
    C_cells(g, px, py, pw, ph, 36, 14, (i) => (spec(XL(px + (i + 0.5) * pw / 36, px, pw)) + eq(XL(px + (i + 0.5) * pw / 36, px, pw)) + 80) / 80, TC.eq);
    C_dotcurve(g, Array.from({ length: Math.floor(pw) }, (_, k) => [px + k, py + ph * 0.45 - eq(XL(px + k, px, pw)) * (ph / 30)]), "#ffffff", 5);
    C_dial(g, x + w * 0.62 + 50, y + h / 2 - 12, 30, 0.375, TC.eq, "GAIN", "−4.5 dB", { bi: true }); C_dial(g, x + w * 0.62 + 140, y + h / 2 - 12, 30, 0.42, TC.eq, "FREQ", "380 Hz"); }
  function C_rackComp(g, x, y, w, h) { C_frame(g, x, y, w, h, TC.comp, "02 COMP", "SC KICK"); const px = x + 20, py = y + 36, pw = w * 0.5, ph = h - 56;
    const N = 40; for (let i = 0; i < N; i++) { const v = COMP.gr[i * 6] / 12, n = Math.round(v * 12); for (let j = 0; j < 12; j++) { g.fillStyle = j < n ? TC.comp : A(TC.comp, 0.06); g.fillRect(px + i * (pw / N) + 1, py + j * (ph / 12) + 1, pw / N - 2, ph / 12 - 2); } }
    T(g, "GAIN REDUCTION", x + w * 0.56 + 10, y + 52, TC.dim, FC(11), { t: 2 }); glow(g, TC.comp, 10, () => C_seg(g, "-6.2", x + w * 0.56 + 10, y + 60, 40, TC.comp, A(TC.comp, 0.06)));
    C_dial(g, x + w - 60, y + h / 2 + 6, 26, 0.55, TC.comp, "THRESH", "−18"); }
  function C_float(g, x, y, w, h) { g.save(); g.shadowColor = A(TC.tune, 0.5); g.shadowBlur = 30; C_frame(g, x, y, w, h, TC.tune, "TUNE", "DETACHED ⇲"); g.restore(); C_frame(g, x, y, w, h, TC.tune, "TUNE", "DETACHED ⇲");
    T(g, "NOTE", x + 24, y + 56, TC.dim, FC(11), { t: 2 }); T(g, "A4", x + 24, y + 110, TC.tune, FC(56)); T(g, "DEVIATION", x + 140, y + 56, TC.dim, FC(11), { t: 2 }); glow(g, TC.tune, 10, () => C_seg(g, "-35", x + 140, y + 66, 44, TC.tune, A(TC.tune, 0.06)));
    C_dial(g, x + 70, y + h - 80, 30, 0.03, TC.tune, "RETUNE", "0 ms"); C_dial(g, x + 190, y + h - 80, 30, 0.3, TC.tune, "HUMAN", "30 %"); C_dial(g, x + 310, y + h - 80, 30, 1, TC.tune, "MIX", "100 %"); }
  function C_workspace(g, w, h) { g.fillStyle = TC.bg; g.fillRect(0, 0, w, h); C_top(g, w);
    C_frame(g, 8, 92, 200, h - 370, TC.dim, "BROWSE", ""); BROWSER.forEach((b, i) => { const yy = 136 + i * 32; g.fillStyle = i === 2 ? A(TC.tune, 0.15) : TC.plate2; g.fillRect(22, yy - 16, 172, 26); if (i === 2) { g.fillStyle = TC.tune; g.fillRect(22, yy - 16, 4, 26); } T(g, b.toUpperCase(), 34, yy + 2, i === 2 ? TC.tune : TC.text, FC(14), { t: 1.5 }); });
    C_arr(g, 216, 92, w - 224, h - 370); C_rackEq(g, 8, h - 268, 560, 260); C_rackComp(g, 576, h - 268, 500, 260); C_float(g, w - 440, h - 330, 420, 300); }
  function C_editor(g, w, h, col, title, code) { g.fillStyle = TC.bg; g.fillRect(0, 0, w, h); C_frame(g, 10, 10, w - 20, h - 20, col, title, code); T(g, "⇱ DETACH   ⤢ FULL   ✕", w - 40, 32, TC.dim, FC(13), { a: "right", t: 2 }); }
  function C_eq(g, w, h) { C_editor(g, w, h, TC.eq, "01 EQ", "VOX · 6/8 BANDS · ZERO LATENCY"); const px = 40, py = 60, pw = w - 80, ph = h - 280;
    poly(g, [[px, py], [px + pw, py], [px + pw, py + ph], [px, py + ph]]); g.fillStyle = "#020409"; g.fill();
    C_cells(g, px + 4, py + 4, pw - 8, ph - 8, 96, 30, (i) => { const f = XL(px + 4 + (i + 0.5) * (pw - 8) / 96, px + 4, pw - 8); return (spec(f) + eq(f) + 84) / 84; }, TC.eq);
    C_dotcurve(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph * 0.42 - eq(XL(px + k, px, pw)) * (ph / 34)]), "#ffffff", 6);
    BANDS.forEach((b, i) => { if (b.t === "hp") return; const hx = LX(b.f, px, pw), hy = py + ph * 0.42 - b.g * (ph / 34); glow(g, TC.eq, 16, () => { g.beginPath(); g.moveTo(hx, hy - 12); g.lineTo(hx + 12, hy); g.lineTo(hx, hy + 12); g.lineTo(hx - 12, hy); g.closePath(); g.fillStyle = i === SEL ? TC.eq : TC.plate; g.fill(); g.strokeStyle = TC.eq; g.lineWidth = 2; g.stroke(); }); T(g, String(b.i), hx, hy + 5, i === SEL ? TC.bg : TC.eq, FC(13), { a: "center" }); });
    const dy = h - 130; [["FREQ", 0.42, "380 Hz"], ["GAIN", 0.375, "−4.5 dB", { bi: true, focus: true }], ["Q", 0.35, "1.40"], ["DYN", 0.0, "0 dB"], ["OUTPUT", 0.5, "0.0 dB", { bi: true }], ["MIX", 1, "100 %"]].forEach(([l, v, val, o], i) => C_dial(g, 110 + i * 170, dy, 38, v, TC.eq, l, val, o));
    T(g, "BAND", w - 330, dy - 40, TC.dim, FC(12), { t: 2 }); glow(g, TC.eq, 10, () => C_seg(g, "3", w - 330, dy - 30, 56, TC.eq, A(TC.eq, 0.06))); T(g, "BELL · STEREO", w - 280, dy - 6, TC.text, FC(16), { t: 2 }); }
  function C_comp(g, w, h) { C_editor(g, w, h, TC.comp, "02 COMP", "VOX · SIDECHAIN KICK · RMS"); const px = 40, py = 60, ts = h - 280;
    poly(g, [[px, py], [px + ts, py], [px + ts, py + ts], [px, py + ts]]); g.fillStyle = "#020409"; g.fill(); C_cells(g, px + 4, py + 4, ts - 8, ts - 8, 24, 24, (i) => (cmap(-60 + i * 2.5) + 60) / 60, A(TC.comp, 0.16));
    C_dotcurve(g, Array.from({ length: 61 }, (_, i) => [px + (i / 60) * ts, py + ts - ((cmap(-60 + i) + 60) / 60) * ts]), "#ffffff", 1);
    const hx = px + ts + 20, hw = w - hx - 320; poly(g, [[hx, py], [hx + hw, py], [hx + hw, py + ts], [hx, py + ts]]); g.fillStyle = "#020409"; g.fill();
    const N = 75; for (let i = 0; i < N; i++) { const v = COMP.inp[i * 4], gr = COMP.gr[i * 4], ni = Math.round(v * 24), ng = Math.round((gr / 12) * 12); for (let j = 0; j < 24; j++) { const cw = hw / N, chh = ts / 24; const yy = py + ts - (j + 1) * chh; const inGR = j >= 24 - ng; g.fillStyle = inGR ? TC.comp : j < ni ? A(TC.text, j < ni - Math.round((gr / 40) * 24) ? 0.55 : 0.15) : A(TC.text, 0.03); g.fillRect(hx + i * cw + 1, yy + 1, cw - 2, chh - 2); } }
    const mx = w - 300; T(g, "GAIN REDUCTION", mx, py + 16, TC.dim, FC(12), { t: 2 }); glow(g, TC.comp, 12, () => C_seg(g, "-6.2", mx, py + 26, 70, TC.comp, A(TC.comp, 0.06)));
    for (let i = 0; i < 2; i++) C_cells(g, mx + i * 40, py + 120, 30, ts - 130, 1, 30, () => [0.78, 0.7][i], TC.text); C_cells(g, mx + 90, py + 120, 30, ts - 130, 1, 30, () => 0.28, TC.comp); T(g, "IN   OUT   GR", mx, py + ts + 4, TC.dim, FC(12), { t: 2 });
    const dy = h - 130; [["THRESH", 0.55, "−18 dB", { focus: true }], ["RATIO", 0.4, "4 : 1"], ["ATTACK", 0.2, "3 ms"], ["RELEASE", 0.45, "80 ms"], ["KNEE", 0.3, "6 dB"], ["MAKEUP", 0.6, "+4.5 dB"], ["MIX", 1, "100 %"]].forEach(([l, v, val, o], i) => C_dial(g, 100 + i * 160, dy, 36, v, TC.comp, l, val, o)); }
  function C_tune(g, w, h) { C_editor(g, w, h, TC.tune, "03 TUNE", "VOX · C MAJOR · HARD"); const px = 90, py = 60, pw = w - 140, ph = h - 260, lo = 61.5, hi = 71.5, rh = ph / (hi - lo), ny = (n) => py + ph - (n - lo) * rh, tx = (i) => px + (i / 210) * pw;
    poly(g, [[px, py], [px + pw, py], [px + pw, py + ph], [px, py + ph]]); g.fillStyle = "#020409"; g.fill();
    const cols = 105; for (let n = 62; n <= 71; n++) { const inS = [0, 2, 4, 5, 7, 9, 11].includes(n % 12); T(g, NN[n % 12], px - 12, ny(n) + 5, inS ? TC.text : TC.dim, FC(14), { a: "right" });
      for (let i = 0; i < cols; i++) { const t = (i / cols) * 210, note = NOTES.find(([a, b, nn]) => nn === n && t >= a && t <= b); g.fillStyle = note ? (NOTES.indexOf(note) === 3 ? "#ffffff" : TC.tune) : A(TC.tune, inS ? 0.06 : 0.02); g.fillRect(px + i * (pw / cols) + 1, ny(n) - rh / 2 + 2, pw / cols - 2, rh - 4); } }
    PITCH.raw.forEach((q, i) => { if (q && i % 2 === 0) { g.fillStyle = A("#ffffff", 0.4); g.fillRect(tx(q[0]) - 1, ny(q[1]) - 1, 2, 2); } });
    C_dotcurve(g, PITCH.cor.filter(Boolean).map((q) => [tx(q[0]), ny(q[1])]), TC.shaper, 2);
    const dy = h - 120; [["RETUNE", 0.02, "0 ms", { focus: true }], ["HUMAN", 0.3, "30 %"], ["VIBRATO", 0.25, "25 %"], ["FORMANT", 0.5, "0 st", { bi: true }], ["MIX", 1, "100 %"]].forEach(([l, v, val, o], i) => C_dial(g, 110 + i * 170, dy, 36, v, TC.tune, l, val, o));
    T(g, "NOTE", w - 400, dy - 40, TC.dim, FC(12), { t: 2 }); T(g, "A4", w - 400, dy + 20, TC.tune, FC(64)); T(g, "CENTS", w - 270, dy - 40, TC.dim, FC(12), { t: 2 }); glow(g, TC.tune, 12, () => C_seg(g, "-35", w - 270, dy - 30, 56, TC.tune, A(TC.tune, 0.06))); }
  function C_shaper(g, w, h) { C_editor(g, w, h, TC.shaper, "08 SHAPER", "VOX · VOLUME · 1 BAR · SYNC"); const px = 40, py = 60, pw = w - 80, ph = h - 260;
    poly(g, [[px, py], [px + pw, py], [px + pw, py + ph], [px, py + ph]]); g.fillStyle = "#020409"; g.fill();
    const cols = 64, rows = 20; for (let i = 0; i < cols; i++) { const v = sval((i + 0.5) / cols), n = Math.round(v * rows); for (let j = 0; j < rows; j++) { g.fillStyle = j < n ? A(TC.shaper, i === 38 ? 1 : 0.55) : A(TC.shaper, 0.04); g.fillRect(px + i * (pw / cols) + 2, py + ph - (j + 1) * (ph / rows) + 2, pw / cols - 4, ph / rows - 4); } }
    C_dotcurve(g, Array.from({ length: pw }, (_, k) => [px + k, py + ph - sval(k / pw) * ph]), "#ffffff", 4);
    SPTS.forEach(([x, y], i) => glow(g, TC.shaper, 12, () => { g.beginPath(); g.arc(px + x * pw, py + ph - y * ph, i === 9 ? 9 : 6, 0, 7); g.fillStyle = i === 9 ? "#ffffff" : TC.shaper; g.fill(); }));
    ["VOLUME", "PAN", "FILTER", "TIME"].forEach((s, i) => { const x = w - 520 + i * 120, y = h - 170; poly(g, [[x + 6, y], [x + 110, y], [x + 116, y + 6], [x + 116, y + 34], [x + 110, y + 40], [x + 6, y + 40], [x, y + 34], [x, y + 6]]); g.fillStyle = i === 0 ? A(TC.shaper, 0.2) : TC.plate2; g.fill(); g.strokeStyle = i === 0 ? TC.shaper : TC.edge; g.lineWidth = 2; g.stroke(); T(g, s, x + 58, y + 26, i === 0 ? TC.shaper : TC.text, FC(14), { a: "center", t: 2 }); });
    const dy = h - 110; [["DEPTH", 0.8, "80 %", { focus: true }], ["SMOOTH", 0.2, "2 ms"], ["PHASE", 0.5, "0°", { bi: true }], ["RATE", 0.6, "1 BAR"]].forEach(([l, v, val, o], i) => C_dial(g, 100 + i * 170, dy, 34, v, TC.shaper, l, val, o)); }

  // ============================ dispatch ============================
  const LOOKS = {
    terminal: { workspace: A_workspace, eq: A_eq, comp: A_comp, tune: A_tune, shaper: A_shaper },
    field: { workspace: B_workspace, eq: B_eq, comp: B_comp, tune: B_tune, shaper: B_shaper },
    console: { workspace: C_workspace, eq: C_eq, comp: C_comp, tune: C_tune, shaper: C_shaper },
  };
  function render() { document.querySelectorAll("canvas[data-look]").forEach((cv) => { const { g, w, h } = setup(cv); try { LOOKS[cv.dataset.look][cv.dataset.view](g, w, h); } catch (e) { g.fillStyle = "red"; g.font = "14px monospace"; g.fillText(String(e), 10, 20); console.error(e); } }); }
  window.addEventListener("DOMContentLoaded", () => { render(); if (document.fonts && document.fonts.ready) document.fonts.ready.then(render); });
})();
