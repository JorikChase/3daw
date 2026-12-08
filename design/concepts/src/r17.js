// R17 experimental "3die" theme boards. Canvas 2D, no external assets (fonts fall back to system;
// the dot-matrix type is drawn from glyph bitmaps defined below, an original 5x7 face for 3DAW).
// Still frames of live data only (D36). Built into design/concepts/R17-*.html by build_r17.py.
(function () {
  "use strict";

  // ---------------- palettes (proposals; yellow-led first) ----------------
  const PAL = {
    lemon: { name: "Lemon Signal", bg: "#050505", panel: "#0b0b0a", well: "#000000", line: "#2a2a22", ink: "#f2ee3a", ink2: "#8f8c22", text: "#f4f1e6", dim: "#77756a",
      acc: ["#f2ee3a", "#ff3fd0", "#a8e03a", "#5fd38a", "#6ab7f0", "#f5b84a"], hot: "#ff3fd0", cool: "#6ab7f0", field: ["#ff3fd0", "#a8e03a", "#c9b8ff"] },
    specimen: { name: "Specimen", bg: "#030306", panel: "#07070c", well: "#000000", line: "#24243a", ink: "#f6e96b", ink2: "#7c7440", text: "#ecebf5", dim: "#6f6f86",
      acc: ["#ff7ac8", "#7af0ff", "#b48cff", "#f6e96b", "#8dffb0", "#ffb38a"], hot: "#ff7ac8", cool: "#7af0ff", field: ["#ff7ac8", "#7af0ff", "#b48cff"] },
    amber: { name: "Amber Record", bg: "#0a0704", panel: "#100b06", well: "#060402", line: "#3a2a14", ink: "#ffb000", ink2: "#7a5410", text: "#ffe7b8", dim: "#8a6a3a",
      acc: ["#ffb000", "#ffd27a", "#ff7a1a", "#39d0ff", "#ffe7b8", "#c98a2a"], hot: "#ff7a1a", cool: "#39d0ff", field: ["#ff7a1a", "#ffb000", "#5a2a08"] },
    paper: { name: "Paper Data", bg: "#efede6", panel: "#f7f6f1", well: "#ffffff", line: "#1a1a1a", ink: "#111111", ink2: "#9a9890", text: "#111111", dim: "#7a7870",
      acc: ["#111111", "#e8d500", "#ff2e88", "#1f6bff", "#00a86b", "#ff6a00"], hot: "#ff2e88", cool: "#1f6bff", field: ["#e8d500", "#111111", "#ff2e88"] },
    monofield: { name: "Mono Field", bg: "#000000", panel: "#050505", well: "#000000", line: "#262626", ink: "#ffffff", ink2: "#6a6a6a", text: "#ffffff", dim: "#6a6a6a",
      acc: ["#ffffff", "#bdbdbd", "#f2ee3a", "#ff2a2a", "#8a8a8a", "#e0e0e0"], hot: "#ff2a2a", cool: "#f2ee3a", field: ["#ffffff", "#5a5a5a", "#1a1a1a"] },
    phosphor: { name: "Washed Phosphor", bg: "#060a08", panel: "#0a100d", well: "#030604", line: "#1e2e24", ink: "#b8f5c8", ink2: "#4a7a58", text: "#dff5e4", dim: "#5f7d68",
      acc: ["#b8f5c8", "#8fd6e6", "#f2ee3a", "#ff8a5a", "#c8e6a0", "#7fb8a8"], hot: "#f2ee3a", cool: "#8fd6e6", field: ["#2a5a3a", "#8fd6e6", "#b8f5c8"] },
  };
  let PK = "lemon";
  const P = () => PAL[PK];

  // ---------------- helpers ----------------
  function rgb(h) { h = h.replace("#", ""); return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16)); }
  function A(h, a) { const [r, g, b] = rgb(h); return `rgba(${r},${g},${b},${a})`; }
  function mix(a, b, t) { const x = rgb(a), y = rgb(b); return "#" + x.map((v, i) => Math.round(v + (y[i] - v) * t).toString(16).padStart(2, "0")).join(""); }
  let seed = 1; const rs = (s) => (seed = s); const rnd = () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
  function noise1(x, s) { const i = Math.floor(x), f = x - i, h = (n) => { const v = Math.sin((n + s * 131.7) * 12.9898) * 43758.5453; return v - Math.floor(v); }; const u = f * f * (3 - 2 * f); return h(i) * (1 - u) + h(i + 1) * u; }
  function setup(cv) {
    const dpr = window.devicePixelRatio || 1, w = +cv.dataset.w, h = +cv.dataset.h;
    cv.width = w * dpr; cv.height = h * dpr; cv.style.width = w + "px"; cv.style.height = h + "px";
    const g = cv.getContext("2d"); g.setTransform(dpr, 0, 0, dpr, 0, 0); g.clearRect(0, 0, w, h); return { g, w, h };
  }
  const MONO = "'Space Mono','JetBrains Mono','SF Mono',ui-monospace,monospace";
  const ROUND = "'Varela Round','Nunito','SF Pro Rounded',ui-rounded,system-ui,sans-serif";
  const GROT = "'Space Grotesk','Inter',system-ui,sans-serif";
  function T(g, s, x, y, col, size, o) {
    o = o || {}; g.font = `${o.w || 400} ${size}px ${o.f || MONO}`; g.fillStyle = col; g.textAlign = o.a || "left"; g.textBaseline = o.b || "alphabetic";
    g.letterSpacing = (o.t || 0) + "px"; g.fillText(o.u === false ? s : s.toUpperCase(), x, y); g.letterSpacing = "0px";
  }
  function chamfer(g, x, y, w, h, k, notch) {
    g.beginPath(); k = Math.min(k, w / 2, h / 2);
    if (notch) { g.moveTo(x + k, y); g.lineTo(x + w, y); g.lineTo(x + w, y + h - k); g.lineTo(x + w - k, y + h); g.lineTo(x, y + h); g.lineTo(x, y + k); }
    else { g.moveTo(x + k, y); g.lineTo(x + w - k, y); g.lineTo(x + w, y + k); g.lineTo(x + w, y + h - k); g.lineTo(x + w - k, y + h); g.lineTo(x + k, y + h); g.lineTo(x, y + h - k); g.lineTo(x, y + k); }
    g.closePath();
  }
  function line(g, pts) { g.beginPath(); pts.forEach((p, i) => (i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1]))); }
  function glow(g, col, blur, fn) { g.save(); g.shadowColor = col; g.shadowBlur = blur; fn(); g.restore(); fn(); }

  // ---------------- 3DAW Dot: an original 5x7 dot-matrix face ----------------
  const DOT = {
    A: "01110 10001 10001 11111 10001 10001 10001", B: "11110 10001 10001 11110 10001 10001 11110", C: "01111 10000 10000 10000 10000 10000 01111",
    D: "11110 10001 10001 10001 10001 10001 11110", E: "11111 10000 10000 11110 10000 10000 11111", F: "11111 10000 10000 11110 10000 10000 10000",
    G: "01111 10000 10000 10011 10001 10001 01111", H: "10001 10001 10001 11111 10001 10001 10001", I: "11111 00100 00100 00100 00100 00100 11111",
    J: "00111 00010 00010 00010 00010 10010 01100", K: "10001 10010 10100 11000 10100 10010 10001", L: "10000 10000 10000 10000 10000 10000 11111",
    M: "10001 11011 10101 10101 10001 10001 10001", N: "10001 11001 10101 10011 10001 10001 10001", O: "01110 10001 10001 10001 10001 10001 01110",
    P: "11110 10001 10001 11110 10000 10000 10000", Q: "01110 10001 10001 10001 10101 10010 01101", R: "11110 10001 10001 11110 10100 10010 10001",
    S: "01111 10000 10000 01110 00001 00001 11110", T: "11111 00100 00100 00100 00100 00100 00100", U: "10001 10001 10001 10001 10001 10001 01110",
    V: "10001 10001 10001 10001 10001 01010 00100", W: "10001 10001 10001 10101 10101 10101 01010", X: "10001 10001 01010 00100 01010 10001 10001",
    Y: "10001 10001 01010 00100 00100 00100 00100", Z: "11111 00001 00010 00100 01000 10000 11111",
    0: "01110 10011 10101 10101 10101 11001 01110", 1: "00100 01100 00100 00100 00100 00100 01110", 2: "01110 10001 00001 00110 01000 10000 11111",
    3: "11110 00001 00001 01110 00001 00001 11110", 4: "00010 00110 01010 10010 11111 00010 00010", 5: "11111 10000 11110 00001 00001 10001 01110",
    6: "00110 01000 10000 11110 10001 10001 01110", 7: "11111 00001 00010 00100 01000 01000 01000", 8: "01110 10001 10001 01110 10001 10001 01110",
    9: "01110 10001 10001 01111 00001 00010 01100", "-": "00000 00000 00000 11111 00000 00000 00000", ".": "00000 00000 00000 00000 00000 01100 01100",
    ":": "00000 01100 01100 00000 01100 01100 00000", "/": "00001 00010 00010 00100 01000 01000 10000", "+": "00000 00100 00100 11111 00100 00100 00000",
    ">": "01000 00100 00010 00001 00010 00100 01000", "%": "11001 11010 00010 00100 01000 01011 10011", " ": "00000 00000 00000 00000 00000 00000 00000",
    "▸": "10000 11000 11100 11110 11100 11000 10000", "·": "00000 00000 00000 00100 00000 00000 00000", "#": "01010 01010 11111 01010 11111 01010 01010",
    "=": "00000 00000 11111 00000 11111 00000 00000", "*": "00000 10101 01110 11111 01110 10101 00000",
  };
  // style: square | round | led (dim off-dots) | glitch (random dropouts)
  function dot(g, s, x, y, cell, col, style, offCol) {
    s = String(s).toUpperCase(); let cx = x;
    for (const ch of s) {
      const m = DOT[ch] || DOT[" "]; const rows = m.split(" ");
      for (let r = 0; r < 7; r++) for (let c = 0; c < 5; c++) {
        const on = rows[r][c] === "1"; const px = cx + c * cell, py = y + r * cell;
        if (!on && style === "led" && offCol) { g.fillStyle = offCol; g.fillRect(px + cell * 0.15, py + cell * 0.15, cell * 0.7, cell * 0.7); }
        if (!on) continue; if (style === "glitch" && rnd() < 0.12) continue;
        g.fillStyle = col;
        if (style === "round" || style === "led") { g.beginPath(); g.arc(px + cell / 2, py + cell / 2, cell * 0.42, 0, 7); g.fill(); }
        else g.fillRect(px, py, cell - (cell > 2 ? 0.6 : 0), cell - (cell > 2 ? 0.6 : 0));
      }
      cx += 6 * cell;
    }
    return cx - x;
  }
  const dotW = (s, cell) => String(s).length * 6 * cell - cell;
  function dotOutline(g, s, x, y, cell, col) { // giant outlined dot words (backdrop watermark)
    s = String(s).toUpperCase(); let cx = x; g.strokeStyle = col; g.lineWidth = 1;
    for (const ch of s) { const rows = (DOT[ch] || DOT[" "]).split(" ");
      for (let r = 0; r < 7; r++) for (let c = 0; c < 5; c++) if (rows[r][c] === "1") g.strokeRect(cx + c * cell + 0.5, y + r * cell + 0.5, cell - 1, cell - 1);
      cx += 6 * cell; }
  }

  // ---------------- motifs ----------------
  function chevrons(g, x, y, s, cols) { // stacked tri-chevron family mark (3die reference; see R17 §5 on use)
    cols.forEach((c, i) => { const yy = y + i * s * 0.42; g.beginPath(); g.moveTo(x, yy + s * 0.5); g.lineTo(x + s / 2, yy); g.lineTo(x + s, yy + s * 0.5); g.lineTo(x + s * 0.78, yy + s * 0.5); g.lineTo(x + s / 2, yy + s * 0.22); g.lineTo(x + s * 0.22, yy + s * 0.5); g.closePath(); g.fillStyle = c; g.fill(); });
  }
  function astroid(g, cx, cy, r, col) { g.beginPath(); for (let i = 0; i <= 64; i++) { const t = (i / 64) * Math.PI * 2; const x = cx + r * Math.pow(Math.cos(t), 3), y = cy + r * Math.pow(Math.sin(t), 3); i ? g.lineTo(x, y) : g.moveTo(x, y); } g.closePath(); g.fillStyle = col; g.fill(); }
  function tag(g, x, y, s, col, count, sel) { // "> LABEL +n" outlined mono tag (specimen-map HUD)
    g.font = `600 9px ${MONO}`; g.letterSpacing = "1px"; const label = "> " + s.toUpperCase() + (count ? "  +" + count : "");
    const w = g.measureText(label).width + 12; g.letterSpacing = "0px";
    g.fillStyle = A(col, sel ? 0.22 : 0.1); g.fillRect(x, y, w, 15); g.strokeStyle = col; g.lineWidth = 1; g.strokeRect(x + 0.5, y + 0.5, w - 1, 14);
    g.fillStyle = col; g.fillRect(x, y, 2, 15);
    T(g, label, x + 7, y + 11, sel ? P().text : col, 9, { w: 600, t: 1 }); return w;
  }
  function falseField(g, x, y, w, h, cols, s) { // false-colour organic field (inverted-photo feel), procedural
    g.save(); g.beginPath(); g.rect(x, y, w, h); g.clip(); rs(s || 3);
    for (let i = 0; i < 26; i++) { const cx = x + rnd() * w, cy = y + rnd() * h, r = 20 + rnd() * Math.max(w, h) * 0.25; const c = cols[i % cols.length];
      const gr = g.createRadialGradient(cx, cy, 0, cx, cy, r); gr.addColorStop(0, A(c, 0.35)); gr.addColorStop(1, A(c, 0)); g.fillStyle = gr; g.fillRect(x, y, w, h); }
    g.strokeStyle = A(cols[1], 0.5); g.lineWidth = 1.2; // branch-like strokes
    for (let k = 0; k < 9; k++) { let px = x + rnd() * w, py = y + h, a = -Math.PI / 2 + (rnd() - 0.5); g.beginPath(); g.moveTo(px, py);
      for (let j = 0; j < 24; j++) { a += (rnd() - 0.5) * 0.5; px += Math.cos(a) * 9; py += Math.sin(a) * 9; g.lineTo(px, py); } g.stroke(); }
    g.restore();
  }
  function binaryTiles(g, x, y, w, h, cell, col, s, density) { // Age-of-Data style binary pattern blocks
    rs(s || 5); g.fillStyle = col;
    for (let by = 0; by < h; by += cell * 6) for (let bx = 0; bx < w; bx += cell * 6) {
      const mode = Math.floor(rnd() * 5);
      for (let j = 0; j < 6; j++) for (let i = 0; i < 6; i++) { let on;
        switch (mode) { case 0: on = (i + j) % 2 === 0; break; case 1: on = i < j; break; case 2: on = (i * j) % 3 === 0; break; case 3: on = j % 2 === 0; break; default: on = rnd() < (density || 0.5); }
        if (on && x + bx + i * cell < x + w && y + by + j * cell < y + h) g.fillRect(x + bx + i * cell, y + by + j * cell, cell - 0.8, cell - 0.8); }
    }
  }
  function contourOrb(g, cx, cy, r, P_) { // orb launcher: organic fill + contour lines (3die audio tools reference, redrawn)
    g.save(); g.beginPath(); g.arc(cx, cy, r, 0, 7); g.clip();
    g.fillStyle = P_.well; g.fillRect(cx - r, cy - r, r * 2, r * 2);
    for (let k = 1; k < 12; k++) { g.beginPath(); for (let i = 0; i <= 80; i++) { const t = (i / 80) * Math.PI * 2, rr = r * (0.15 + k * 0.08) * (1 + 0.12 * Math.sin(3 * t + k)); const x = cx + r * 0.35 + Math.cos(t) * rr * 0.7, y = cy + r * 0.2 + Math.sin(t) * rr; i ? g.lineTo(x, y) : g.moveTo(x, y); } g.strokeStyle = A(P_.text, 0.35); g.lineWidth = 0.8; g.stroke(); }
    g.beginPath(); g.moveTo(cx - r, cy - r); for (let i = 0; i <= 40; i++) { const t = i / 40, yy = cy - r + t * 2 * r, xx = cx - r * 0.1 + Math.sin(t * 5) * r * 0.25; g.lineTo(xx, yy); } g.lineTo(cx - r, cy + r); g.closePath(); g.fillStyle = P_.ink; g.fill();
    g.beginPath(); g.ellipse(cx + r * 0.05, cy - r * 0.62, r * 0.45, r * 0.22, -0.2, 0, 7); g.fillStyle = P_.text; g.fill();
    g.restore(); g.beginPath(); g.arc(cx, cy, r, 0, 7); g.strokeStyle = A(P_.text, 0.6); g.lineWidth = 1; g.stroke();
  }
  function scan(g, x, y, w, h, a) { g.fillStyle = `rgba(0,0,0,${a})`; for (let yy = y; yy < y + h; yy += 3) g.fillRect(x, yy + 2, w, 1); }
  function scaleBar(g, x, y, w, label, col) { g.fillStyle = col; g.fillRect(x, y, w, 1.5); g.fillRect(x, y - 3, 1.5, 4.5); g.fillRect(x + w - 1.5, y - 3, 1.5, 4.5); T(g, label, x + w + 6, y + 3, col, 9, { t: 1 }); }
  function statusLine(g, x, y, items, P_) { let cx = x; items.forEach(([k, v], i) => { T(g, k, cx, y, P_.dim, 9, { t: 1 }); cx += g.measureText(k.toUpperCase()).width + 9 + 5; T(g, v, cx, y, P_.ink, 9, { w: 700, t: 1 }); cx += g.measureText(String(v).toUpperCase()).width + 9 + 14; }); }
  function frame(g, x, y, w, h, P_, o) {
    o = o || {}; const k = o.k == null ? 10 : o.k;
    chamfer(g, x, y, w, h, k, o.notch); g.fillStyle = o.fill || P_.panel; g.fill(); g.strokeStyle = o.stroke || P_.line; g.lineWidth = 1; g.stroke();
    if (o.brackets) { const L = 10, c = o.bcol || P_.ink; g.strokeStyle = c; g.lineWidth = 1.5; g.beginPath();
      [[x + 3, y + 3, 1, 1], [x + w - 3, y + 3, -1, 1], [x + 3, y + h - 3, 1, -1], [x + w - 3, y + h - 3, -1, -1]].forEach(([cx, cy, dx, dy]) => { g.moveTo(cx + dx * L, cy); g.lineTo(cx, cy); g.lineTo(cx, cy + dy * L); }); g.stroke(); }
    if (o.title) { dot(g, o.title, x + 12, y + 9, 1.6, o.tcol || P_.ink, "square"); if (o.code) T(g, o.code, x + w - 12, y + 18, P_.dim, 9, { a: "right", t: 1 }); g.fillStyle = A(P_.ink, 0.35); for (let xx = x + 12; xx < x + w - 12; xx += 3) g.fillRect(xx, y + 25, 1, 1); }
  }

  // ---------------- data ----------------
  const FS = 48000; const fx = (f, x, w) => x + (Math.log(f / 20) / Math.log(1000)) * w; const xf = (px, x, w) => 20 * Math.pow(1000, (px - x) / w);
  function bq(t, f, gdb, q) { const A_ = Math.pow(10, gdb / 40), w0 = 2 * Math.PI * f / FS, c = Math.cos(w0), s = Math.sin(w0), al = s / (2 * q);
    if (t === "pk") return [1 + al * A_, -2 * c, 1 - al * A_, 1 + al / A_, -2 * c, 1 - al / A_];
    if (t === "hp") return [(1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + al, -2 * c, 1 - al];
    const sq = 2 * Math.sqrt(A_) * al; if (t === "ls") return [A_ * (A_ + 1 - (A_ - 1) * c + sq), 2 * A_ * (A_ - 1 - (A_ + 1) * c), A_ * (A_ + 1 - (A_ - 1) * c - sq), A_ + 1 + (A_ - 1) * c + sq, -2 * (A_ - 1 + (A_ + 1) * c), A_ + 1 + (A_ - 1) * c - sq];
    return [A_ * (A_ + 1 + (A_ - 1) * c + sq), -2 * A_ * (A_ - 1 + (A_ + 1) * c), A_ * (A_ + 1 + (A_ - 1) * c - sq), A_ + 1 - (A_ - 1) * c + sq, 2 * (A_ - 1 - (A_ + 1) * c), A_ + 1 - (A_ - 1) * c - sq]; }
  function mag(c, f) { const w = 2 * Math.PI * f / FS, c1 = Math.cos(w), s1 = Math.sin(w), c2 = Math.cos(2 * w), s2 = Math.sin(2 * w); const nr = c[0] + c[1] * c1 + c[2] * c2, ni = -(c[1] * s1 + c[2] * s2), dr = c[3] + c[4] * c1 + c[5] * c2, di = -(c[4] * s1 + c[5] * s2); return 10 * Math.log10((nr * nr + ni * ni) / (dr * dr + di * di)); }
  const BANDS = [["hp", 36, 0, 0.8], ["ls", 110, 3, 0.7], ["pk", 380, -4.5, 1.4], ["pk", 2400, 3, 0.9], ["pk", 6300, -5.5, 5], ["hs", 11000, 2.5, 0.7]].map(([t, f, gd, q]) => ({ t, f, g: gd, q, c: bq(t, f, gd, q) }));
  const eq = (f) => BANDS.reduce((s, b) => s + mag(b.c, f), 0);
  const spec = (f, s) => -24 - 3.2 * Math.log2(Math.max(f, 40) / 100) + 7 * Math.exp(-Math.pow(Math.log2(f / 62), 2) * 3) + 3 * Math.exp(-Math.pow(Math.log2(f / 3000), 2) * 1.5) + (noise1(Math.log2(f) * 6, s || 1) - 0.5) * 8;
  const wav = (i, s) => { const env = 0.25 + 0.75 * Math.exp(-((i % 64) / 14)); return env * (0.55 + 0.45 * noise1(i * 0.6, s)); };

  // ---------------- data-viz motifs (board: dataviz) ----------------
  const VIZ = {
    spectrumDots(g, x, y, w, h, P_) { const cols = 72, rows = 28, cw = w / cols, ch = h / rows;
      for (let i = 0; i < cols; i++) { const f = xf(x + (i + 0.5) * cw, x, w), d = spec(f) + eq(f), lv = Math.max(0, Math.min(rows, Math.round(((d + 84) / 84) * rows)));
        for (let j = 0; j < rows; j++) { const on = j < lv; g.fillStyle = on ? (j > rows * 0.78 ? P_.hot : P_.ink) : A(P_.ink, 0.07); g.beginPath(); g.arc(x + i * cw + cw / 2, y + h - j * ch - ch / 2, Math.min(cw, ch) * 0.32, 0, 7); g.fill(); } }
      const pts = []; for (let px = 0; px <= w; px += 2) pts.push([x + px, y + h / 2 - eq(xf(x + px, x, w)) * (h / 40)]);
      glow(g, A(P_.text, 0.8), 8, () => { line(g, pts); g.strokeStyle = P_.text; g.lineWidth = 1.5; g.stroke(); }); },
    spectrumBinary(g, x, y, w, h, P_) { const cols = 48, rows = 20, cw = w / cols, ch = h / rows; rs(9);
      for (let i = 0; i < cols; i++) { const f = xf(x + (i + 0.5) * cw, x, w), lv = ((spec(f) + 84) / 84) * rows;
        for (let j = 0; j < rows; j++) { const p = Math.max(0, Math.min(1, lv - j)); if (rnd() < p * 0.92) { g.fillStyle = j > lv - 2 ? P_.ink : A(P_.text, 0.85); g.fillRect(x + i * cw + 0.5, y + h - (j + 1) * ch + 0.5, cw - 1, ch - 1); } } } },
    spectrumLines(g, x, y, w, h, P_) { for (let k = 0; k < 14; k++) { const yo = y + 12 + k * (h - 24) / 14, s = k + 2, pts = [];
        for (let px = 0; px <= w; px += 3) { const f = xf(x + px, x, w); pts.push([x + px, yo - Math.max(0, (spec(f, s) + 70)) * 0.55]); }
        g.beginPath(); g.moveTo(x, y + h); pts.forEach((p) => g.lineTo(p[0], p[1])); g.lineTo(x + w, y + h); g.closePath(); g.fillStyle = P_.well; g.fill();
        line(g, pts); g.strokeStyle = k === 13 ? P_.ink : A(P_.text, 0.25 + k * 0.04); g.lineWidth = k === 13 ? 1.6 : 1; g.stroke(); } },
    waveDots(g, x, y, w, h, P_) { const n = Math.floor(w / 4); for (let i = 0; i < n; i++) { const a = wav(i, 3) * h * 0.46; for (let yy = -a; yy <= a; yy += 4) { g.fillStyle = Math.abs(yy) > a - 4 ? P_.ink : A(P_.ink, 0.45); g.fillRect(x + i * 4, y + h / 2 + yy, 2.4, 2.4); } } },
    waveBars(g, x, y, w, h, P_) { const n = Math.floor(w / 3); for (let i = 0; i < n; i++) { const a = wav(i, 7) * h * 0.46, b = a * (0.4 + 0.3 * noise1(i * 0.3, 2)); g.fillStyle = A(P_.text, 0.25); g.fillRect(x + i * 3, y + h / 2 - a, 2, a * 2); g.fillStyle = P_.ink; g.fillRect(x + i * 3, y + h / 2 - b, 2, b * 2); } g.fillStyle = A(P_.hot, 0.9); g.fillRect(x + w * 0.62, y, 1, h); },
    waveFalse(g, x, y, w, h, P_) { falseField(g, x, y, w, h, P_.field, 4); const n = Math.floor(w / 2); g.fillStyle = A(P_.bg, 0.55); g.fillRect(x, y, w, h);
      for (let i = 0; i < n; i++) { const a = wav(i, 5) * h * 0.46; g.fillStyle = mix(P_.field[0], P_.field[1], noise1(i * 0.05, 9)); g.fillRect(x + i * 2, y + h / 2 - a, 1.6, a * 2); } },
    pitchTrail(g, x, y, w, h, P_) { const notes = [64, 66, 67, 69, 67, 64], rowH = h / 9; for (let r = 0; r <= 9; r++) { g.fillStyle = A(P_.text, r % 2 ? 0.04 : 0.08); g.fillRect(x, y + r * rowH, w, 1); }
      rs(4); notes.forEach((n, k) => { const a = x + (k / 6) * w, b = x + ((k + 0.85) / 6) * w, ny = y + h - (n - 62) * rowH; g.strokeStyle = P_.ink; g.lineWidth = 1; g.strokeRect(a, ny - rowH / 2 + 2, b - a, rowH - 4);
        dot(g, ["E", "F#", "G", "A", "G", "E"][k], a + 4, ny - 4, 1.2, P_.ink, "square");
        for (let px = a; px < b; px += 2) { const u = (px - a) / (b - a), dev = (0.35 * Math.sin(px * 0.2) + (k % 2 ? -0.3 : 0.3)) * Math.exp(-u * 2) * rowH; for (let q = 0; q < 3; q++) { g.fillStyle = A(P_.hot, 0.35 + 0.6 * rnd()); g.fillRect(px + rnd() * 2, ny + dev + (rnd() - 0.5) * 6, 2, 2); } g.fillStyle = P_.text; g.fillRect(px, ny + dev * 0.2 - 1, 2, 2); } }); },
    meterCells(g, x, y, w, h, P_) { const ch = ["L", "R", "GR", "LUFS"]; ch.forEach((c, k) => { const mx = x + k * (w / 4) + 8, mw = w / 4 - 22, v = [0.78, 0.72, 0.28, 0.6][k], n = 24;
        for (let i = 0; i < n; i++) { const yy = y + h - 22 - (i + 1) * ((h - 30) / n), on = c === "GR" ? i >= n * (1 - v) : i < n * v; g.fillStyle = on ? (c === "GR" ? P_.hot : i > n * 0.85 ? P_.hot : P_.ink) : A(P_.ink, 0.07); g.fillRect(mx, yy, mw, (h - 30) / n - 2); }
        dot(g, c, mx, y + h - 14, 1.3, P_.dim, "square"); T(g, ["-3.1", "-4.0", "-6.2", "-9.4"][k], mx + mw, y + 8, P_.text, 9, { a: "right" }); }); },
    lfoOrbit(g, x, y, w, h, P_) { const cx = x + w / 2, cy = y + h / 2, R = Math.min(w, h) * 0.4; for (let k = 1; k <= 4; k++) { g.beginPath(); g.arc(cx, cy, (R * k) / 4, 0, 7); g.strokeStyle = A(P_.text, 0.1); g.stroke(); }
      for (let k = 0; k < 16; k++) { const a = (k / 16) * Math.PI * 2 - Math.PI / 2; g.beginPath(); g.moveTo(cx + Math.cos(a) * R * 0.98, cy + Math.sin(a) * R * 0.98); g.lineTo(cx + Math.cos(a) * R * (k % 4 ? 1.03 : 1.08), cy + Math.sin(a) * R * (k % 4 ? 1.03 : 1.08)); g.strokeStyle = A(P_.text, 0.5); g.stroke(); }
      const val = (u) => { const t = (u * 4) % 1; return t < 0.06 ? t / 0.06 : 1 - Math.pow(Math.max(0, (t - 0.06) / 0.94), 0.5) * 0.9; };
      const pts = []; for (let i = 0; i <= 256; i++) { const u = i / 256, a = u * Math.PI * 2 - Math.PI / 2, r = R * (0.25 + 0.75 * val(u)); pts.push([cx + Math.cos(a) * r, cy + Math.sin(a) * r]); }
      g.beginPath(); pts.forEach((p, i) => (i ? g.lineTo(p[0], p[1]) : g.moveTo(p[0], p[1]))); g.closePath(); g.fillStyle = A(P_.ink, 0.14); g.fill();
      glow(g, P_.ink, 10, () => { line(g, pts); g.strokeStyle = P_.ink; g.lineWidth = 1.6; g.stroke(); });
      const u = 0.6, a = u * Math.PI * 2 - Math.PI / 2, r = R * (0.25 + 0.75 * val(u)); g.beginPath(); g.moveTo(cx, cy); g.lineTo(cx + Math.cos(a) * R * 1.1, cy + Math.sin(a) * R * 1.1); g.strokeStyle = P_.hot; g.lineWidth = 1; g.stroke(); g.beginPath(); g.arc(cx + Math.cos(a) * r, cy + Math.sin(a) * r, 4, 0, 7); g.fillStyle = P_.hot; g.fill(); },
    grOrb(g, x, y, w, h, P_) { const cx = x + w / 2, cy = y + h / 2, R = Math.max(6, Math.min(w, h) * 0.38); g.beginPath(); g.arc(cx, cy, R, 0, 7); g.strokeStyle = A(P_.text, 0.25); g.stroke();
      for (let i = 0; i < 120; i++) { const a = (i / 120) * Math.PI * 2, gr = Math.max(0, Math.sin(i * 0.37) * 0.5 + Math.sin(i * 0.11) * 0.5) * 0.35; g.beginPath(); g.moveTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); g.lineTo(cx + Math.cos(a) * R * (1 - gr), cy + Math.sin(a) * R * (1 - gr)); g.strokeStyle = A(P_.hot, 0.4 + gr * 1.5); g.lineWidth = 2; g.stroke(); }
      const dc = Math.max(1, Math.min(3, R / 14)); dot(g, "-6.2", cx - dotW("-6.2", dc) / 2, cy - dc * 3.5, dc, P_.ink, "round"); T(g, "dB gr", cx, cy + 26, P_.dim, 9, { a: "center", t: 1 }); },
    spectrumRaw(g, x, y, w, h, P_) { const cw = w - 70; for (let px = 0; px < cw; px += 2) { const f = xf(x + px, x, cw), d = spec(f, 4) + eq(f), yy = y + h - ((d + 84) / 84) * h; g.fillStyle = P_.text; g.fillRect(x + px, yy, 1, y + h - yy); }
      [50, 100, 500, 1000, 5000, 10000].forEach((f) => { const gx = fx(f, x, cw); g.fillStyle = A(P_.text, 0.5); g.fillRect(gx, y + h - 6, 1, 6); });
      for (let r = 0; r < Math.floor(h / 11); r++) { const f = Math.round(40 * Math.pow(1.38, r)); T(g, String(f).padStart(5, "0") + " " + spec(f, 4).toFixed(1), x + w, y + 10 + r * 11, r === 6 ? P_.hot : A(P_.text, 0.75), 8, { a: "right" }); } },
    barcodeMeter(g, x, y, w, h, P_) { const ch = ["IN L", "IN R", "OUT L", "OUT R", "GR"]; const lv = [0.82, 0.76, 0.7, 0.66, 0.3];
      ch.forEach((c, k) => { const bx = x + k * (w / 5) + 6, bw = w / 5 - 18, steps = Math.floor((h - 26) / 2.5);
        for (let i = 0; i < steps; i++) { const yy = y + h - 20 - i * 2.5, on = k === 4 ? i >= steps * (1 - lv[k]) : i < steps * lv[k] && noise1(i * 0.9, k) > 0.12; if (on) { g.fillStyle = k === 4 ? P_.hot : P_.text; g.fillRect(bx, yy, bw, 1); } }
        g.fillStyle = P_.hot; g.fillRect(bx, y + h - 20 - Math.floor(steps * (lv[k] + 0.06)) * 2.5, bw, 1); T(g, c, bx, y + h - 6, P_.dim, 8, { t: 1 }); }); },
    specimenGraph(g, x, y, w, h, P_) { rs(12); const nodes = [[0.3, 0.35, "kick", 0], [0.55, 0.3, "bass", 1], [0.45, 0.62, "vox", 2], [0.75, 0.6, "pad", 3], [0.2, 0.7, "hats", 4]];
      nodes.forEach(([u, v], i) => nodes.forEach(([u2, v2], j) => { if (j > i && rnd() < 0.6) { line(g, [[x + u * w, y + v * h], [x + u2 * w, y + v2 * h]]); g.strokeStyle = A(P_.text, 0.18); g.lineWidth = 1; g.stroke(); } }));
      nodes.forEach(([u, v, n, k]) => { const c = P_.acc[(k + 1) % P_.acc.length], cx = x + u * w, cy = y + v * h, r = 14 + 10 * noise1(k, 3); const gr = g.createRadialGradient(cx, cy, 0, cx, cy, r * 2.2); gr.addColorStop(0, A(c, 0.9)); gr.addColorStop(0.4, A(c, 0.35)); gr.addColorStop(1, A(c, 0)); g.fillStyle = gr; g.beginPath(); g.arc(cx, cy, r * 2.2, 0, 7); g.fill(); tag(g, cx + r + 6, cy - 7, n, c, k + 1, k === 2); });
      scaleBar(g, x + 10, y + h - 12, 50, "1 BAR", P_.dim); },
  };

  // ---------------- elements ----------------
  function drawLogos(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h); const cw = w / 4;
    // 1 dot wordmark
    let x = 20; dot(g, "3DAW", x, 46, 6, P_.ink, "square"); T(g, "1 · dot wordmark (3DAW Dot, 6 px cells)", x, h - 16, P_.dim, 9, { t: 0.5, u: false });
    // 2 three-line 3 (three waveforms forming a 3)
    x = cw + 20; for (let k = 0; k < 3; k++) { const yy = 34 + k * 22, pts = []; for (let i = 0; i <= 60; i++) { const u = i / 60; pts.push([x + 20 + u * 70 + (k === 1 ? 0 : 0), yy + Math.sin(u * Math.PI * (4 + k * 2)) * (6 - k) * (1 - Math.abs(u - 0.5))]); } line(g, pts); g.strokeStyle = P_.acc[k + 3] || P_.ink; g.lineWidth = 3; g.lineCap = "round"; g.stroke(); }
    g.strokeStyle = P_.ink; g.lineWidth = 3; line(g, [[x + 90, 34], [x + 104, 45], [x + 90, 56], [x + 104, 67], [x + 90, 78]]); g.stroke(); T(g, "daw", x + 112, 66, P_.text, 26, { f: ROUND, u: false, w: 700 });
    T(g, "2 · three signals stacked into a 3", x, h - 16, P_.dim, 9, { t: 0.5, u: false });
    // 3 iso cube of meters
    x = 2 * cw + 40; const cx = x + 50, cy = 60, s = 34; const top = [[cx, cy - s], [cx + s, cy - s / 2], [cx, cy], [cx - s, cy - s / 2]], left = [[cx - s, cy - s / 2], [cx, cy], [cx, cy + s], [cx - s, cy + s / 2]], right = [[cx, cy], [cx + s, cy - s / 2], [cx + s, cy + s / 2], [cx, cy + s]];
    [[top, P_.ink], [left, A(P_.ink, 0.5)], [right, A(P_.ink, 0.25)]].forEach(([poly, c]) => { line(g, poly); g.closePath(); g.fillStyle = c; g.fill(); });
    for (let k = 0; k < 4; k++) { const hh = [0.8, 0.5, 0.95, 0.35][k] * s; g.fillStyle = P_.bg; g.fillRect(cx + 5 + k * 7, cy + s - k * 3.5 - 4 - hh * 0.6, 3, hh * 0.6); }
    T(g, "3daw", x + 110, 66, P_.text, 24, { f: GROT, u: false, w: 700 }); T(g, "3 · iso cube = 3D + meters", x, h - 16, P_.dim, 9, { t: 0.5, u: false });
    // 4 astroid + monospace
    x = 3 * cw + 20; glow(g, P_.ink, 14, () => astroid(g, x + 40, 56, 30, P_.ink)); T(g, "3DAW", x + 82, 54, P_.text, 18, { w: 700, t: 6 }); T(g, "OPEN AUDIO WORKSTATION", x + 82, 70, P_.dim, 8, { t: 1.5 });
    T(g, "4 · four-point star + spaced mono", x, h - 16, P_.dim, 9, { t: 0.5, u: false });
  }
  function drawTypeDots(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h);
    dot(g, "ABCDEFGHIJKLMNOPQRSTUVWXYZ", 16, 16, 2.2, P_.ink, "square"); dot(g, "0123456789 -.:/+%>#=*", 16, 40, 2.2, P_.ink, "square");
    dot(g, "-18.0 DB", 16, 70, 4, P_.ink, "round"); dot(g, "120.00 BPM", 220, 70, 4, P_.text, "led", A(P_.ink, 0.08)); rs(3); dot(g, "SOUND VISUAL", 490, 70, 3.4, P_.ink, "glitch");
    T(g, "square · 2.2 px", 16, 118, P_.dim, 9, { t: 0.5, u: false }); T(g, "round · readouts", 16, 132, P_.dim, 9, { t: 0.5, u: false }); T(g, "led · off-dots lit at 8 %", 220, 118, P_.dim, 9, { t: 0.5, u: false }); T(g, "glitch · 12 % dropouts (static)", 490, 118, P_.dim, 9, { t: 0.5, u: false });
    g.save(); g.globalAlpha = 0.5; dotOutline(g, "3DIE", w - 260, 8, 9, A(P_.ink, 0.6)); g.restore(); T(g, "outlined giant dots · backdrop watermark", w - 260, 132, P_.dim, 9, { t: 0.5, u: false }); }
  function drawShapes(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h); const cw = (w - 20) / 6;
    const items = [["chamfer 10", (x, y) => frame(g, x, y, cw - 20, 90, P_, { k: 10 })], ["notch 16", (x, y) => frame(g, x, y, cw - 20, 90, P_, { k: 16, notch: true })],
      ["brackets", (x, y) => frame(g, x, y, cw - 20, 90, P_, { k: 0, brackets: true, stroke: A(P_.line, 0.6) })], ["dot title + rule", (x, y) => frame(g, x, y, cw - 20, 90, P_, { k: 6, title: "EQ 01", code: "PRE" })],
      ["specimen tag", (x, y) => { frame(g, x, y, cw - 20, 90, P_, { k: 0, fill: P_.well }); tag(g, x + 10, y + 20, "drums", P_.acc[1], 4); tag(g, x + 10, y + 44, "vocal", P_.ink, 0, true); }],
      ["crt bezel", (x, y) => { frame(g, x, y, cw - 20, 90, P_, { k: 14, fill: "#141410", stroke: "#3a3a2a" }); g.fillStyle = P_.well; g.beginPath(); g.roundRect(x + 10, y + 10, cw - 40, 70, 12); g.fill(); falseField(g, x + 10, y + 10, cw - 40, 70, P_.field, 8); scan(g, x + 10, y + 10, cw - 40, 70, 0.45); }]];
    items.forEach(([n, fn], i) => { const x = 10 + i * cw + 10, y = 14; fn(x, y); T(g, n, x, 124, P_.dim, 9, { t: 0.5, u: false }); }); }
  function drawTextures(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h); const cw = (w - 20) / 5, hh = 100;
    const items = [["binary tiles", (x, y) => binaryTiles(g, x, y, cw - 20, hh, 3, A(P_.text, 0.8), 5)], ["false-colour field", (x, y) => falseField(g, x, y, cw - 20, hh, P_.field, 2)],
      ["scanlines + glow text", (x, y) => { g.fillStyle = P_.well; g.fillRect(x, y, cw - 20, hh); glow(g, P_.ink, 10, () => dot(g, "REC", x + 14, y + 36, 4, P_.ink, "round")); scan(g, x, y, cw - 20, hh, 0.6); }],
      ["contour orb", (x, y) => { g.fillStyle = P_.well; g.fillRect(x, y, cw - 20, hh); contourOrb(g, x + (cw - 20) / 2, y + hh / 2, 40, P_); }],
      ["particle burst", (x, y) => { g.fillStyle = P_.well; g.fillRect(x, y, cw - 20, hh); rs(2); const cx = x + (cw - 20) / 2, cy = y + hh / 2; for (let i = 0; i < 700; i++) { const a = rnd() * 7, r = Math.pow(rnd(), 0.6) * 60; g.fillStyle = A(i % 9 ? P_.text : P_.ink, 0.3 + rnd() * 0.5); g.fillRect(cx + Math.cos(a) * r * 1.4, cy + Math.sin(a) * r * 0.8, 1, 1); } astroid(g, cx, cy, 8, P_.text); }]];
    items.forEach(([n, fn], i) => { const x = 10 + i * cw + 10, y = 10; g.save(); g.beginPath(); g.rect(x, y, cw - 20, hh); g.clip(); fn(x, y); g.restore(); T(g, n, x, y + hh + 16, P_.dim, 9, { t: 0.5, u: false }); }); }
  function drawCursors(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h);
    const items = [
      ["crosshair + coords", (x, y) => { g.strokeStyle = P_.ink; g.lineWidth = 1; line(g, [[x - 14, y], [x - 4, y]]); g.stroke(); line(g, [[x + 4, y], [x + 14, y]]); g.stroke(); line(g, [[x, y - 14], [x, y - 4]]); g.stroke(); line(g, [[x, y + 4], [x, y + 14]]); g.stroke(); T(g, "2.3.1 · 412HZ", x + 10, y + 22, P_.ink, 8, { t: 0.5 }); }],
      ["bracket selection", (x, y) => { g.fillStyle = A(P_.ink, 0.1); g.fillRect(x - 30, y - 16, 60, 32); g.strokeStyle = P_.ink; g.lineWidth = 1.5; g.beginPath(); [[x - 30, y - 16, 1, 1], [x + 30, y - 16, -1, 1], [x - 30, y + 16, 1, -1], [x + 30, y + 16, -1, -1]].forEach(([cx, cy, dx, dy]) => { g.moveTo(cx + dx * 8, cy); g.lineTo(cx, cy); g.lineTo(cx, cy + dy * 8); }); g.stroke(); }],
      ["marching dots (static)", (x, y) => { for (let i = 0; i < 60; i += 4) { g.fillStyle = P_.ink; g.fillRect(x - 30 + i, y - 16, 2, 1); g.fillRect(x - 30 + i, y + 16, 2, 1); } for (let i = 0; i < 32; i += 4) { g.fillRect(x - 30, y - 16 + i, 1, 2); g.fillRect(x + 30, y - 16 + i, 1, 2); } }],
      ["hatched region", (x, y) => { g.save(); g.beginPath(); g.rect(x - 30, y - 16, 60, 32); g.clip(); g.strokeStyle = A(P_.ink, 0.5); for (let i = -40; i < 80; i += 5) { line(g, [[x - 30 + i, y + 16], [x - 30 + i + 32, y - 16]]); g.stroke(); } g.restore(); g.strokeStyle = P_.ink; g.strokeRect(x - 30.5, y - 16.5, 61, 33); }],
      ["focus = inverted block", (x, y) => { g.fillStyle = P_.ink; g.fillRect(x - 34, y - 9, 68, 18); T(g, "THRESH", x, y + 4, P_.bg, 9, { a: "center", w: 700, t: 1 }); }],
      ["presence tag", (x, y) => { g.fillStyle = P_.acc[1]; g.beginPath(); g.moveTo(x, y); g.lineTo(x + 12, y + 8); g.lineTo(x + 5, y + 9); g.lineTo(x + 3, y + 15); g.closePath(); g.fill(); tag(g, x + 12, y + 12, "jo", P_.acc[1]); }]];
    const cw = w / items.length; items.forEach(([n, fn], i) => { const x = i * cw + cw / 2, y = 46; fn(x, y); T(g, n, i * cw + 14, h - 14, P_.dim, 9, { t: 0.5, u: false }); }); }
  function drawIcons(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h);
    // 7x7 pixel icons, original
    const IC = { play: "1000000 1100000 1110000 1111000 1110000 1100000 1000000", stop: "0000000 0111110 0111110 0111110 0111110 0111110 0000000", rec: "0011100 0111110 1111111 1111111 1111111 0111110 0011100",
      loop: "0111110 1000001 1000101 1000011 1000001 1000001 0111110", metro: "0001000 0001000 0010100 0010100 0100110 0100010 1111111", eq: "0000000 0000000 0001000 0010100 1100011 0000000 1111111",
      comp: "1000000 0100000 0010000 0001000 0000111 0000000 1111111", tune: "0000001 0000011 0000110 0011100 0110000 1100000 0000000", shaper: "1000100 1100110 1010101 1001100 1000100 1000100 1111111",
      mixer: "0100010 0100010 1110010 0100111 0100010 0100010 0100010", browse: "1110000 1011111 1000001 1000001 1000001 1000001 1111111", search: "0111000 1000100 1000100 1000100 0111000 0000110 0000011",
      node: "1100011 1100011 0010100 0001000 0010100 1100011 1100011", star: "0001000 0001000 0011100 1111111 0011100 0001000 0001000", midi: "0111110 1101011 1111111 1011101 1111111 1101011 0111110", cpu: "0101010 1111111 0100010 1101011 0100010 1111111 0101010" };
    let i = 0; for (const [n, m] of Object.entries(IC)) { const x = 18 + (i % 8) * ((w - 20) / 8), y = 16 + Math.floor(i / 8) * 64, cell = 3.4; const rows = m.split(" ");
      for (let r = 0; r < 7; r++) for (let c = 0; c < 7; c++) if (rows[r][c] === "1") { g.fillStyle = n === "rec" ? P_.hot : P_.ink; g.fillRect(x + c * cell, y + r * cell, cell - 0.5, cell - 0.5); }
      T(g, n, x, y + 40, P_.dim, 9, { t: 0.5 }); i++; } }

  // ---------------- panels ----------------
  function topBar(g, x, y, w, P_) {
    g.fillStyle = P_.panel; g.fillRect(x, y, w, 34); g.fillStyle = P_.line; g.fillRect(x, y + 34, w, 1);
    chevrons(g, x + 12, y + 7, 14, [P_.acc[3], P_.acc[4], P_.acc[5]]); dot(g, "3DAW", x + 34, y + 11, 1.7, P_.ink, "square");
    const tx = x + 100; [["▸", 1], ["", 0], ["", 0]].forEach((_, k) => { g.strokeStyle = P_.line; g.strokeRect(tx + k * 26 + 0.5, y + 6.5, 22, 21); });
    g.fillStyle = P_.ink; g.beginPath(); g.moveTo(tx + 8, y + 11); g.lineTo(tx + 16, y + 17); g.lineTo(tx + 8, y + 23); g.fill(); g.fillStyle = P_.text; g.fillRect(tx + 26 + 7, y + 12, 9, 9); g.fillStyle = P_.hot; g.beginPath(); g.arc(tx + 52 + 11, y + 17, 5, 0, 7); g.fill();
    dot(g, "033.2.4", tx + 92, y + 9, 2.3, P_.ink, "led", A(P_.ink, 0.07)); dot(g, "124.00", tx + 230, y + 9, 2.3, P_.text, "led", A(P_.text, 0.05)); T(g, "bpm", tx + 314, y + 24, P_.dim, 9, { t: 1 }); T(g, "4/4", tx + 346, y + 24, P_.text, 10, { t: 1 });
    statusLine(g, x + w - 360, y + 22, [["cpu", "12%"], ["peers", "3"], ["mcp", "on"], ["sr", "48k"]], P_);
    g.strokeStyle = P_.ink; g.strokeRect(x + w - 64.5, y + 7.5, 54, 19); T(g, "⌘K", x + w - 37, y + 21, P_.ink, 10, { a: "center", w: 700, t: 1 });
  }
  function arrangement(g, x, y, w, h, P_) {
    frame(g, x, y, w, h, P_, { k: 0, fill: P_.well });
    // ruler
    g.fillStyle = P_.panel; g.fillRect(x, y, w, 20); for (let b = 0; b < 17; b++) { const bx = x + 120 + b * ((w - 120) / 16); g.fillStyle = A(P_.text, b % 4 ? 0.12 : 0.3); g.fillRect(Math.round(bx), y + (b % 4 ? 12 : 4), 1, b % 4 ? 8 : 16); if (b % 4 === 0) T(g, String(33 + b / 4), bx + 3, y + 12, P_.dim, 9); }
    const tracks = [["kick", 1, "solid"], ["bass", 2, "bars"], ["vox", 3, "dots"], ["pad", 4, "false"], ["hats", 5, "bars"]], th = (h - 40) / tracks.length;
    tracks.forEach(([n, k, style], i) => { const ty = y + 22 + i * th, c = P_.acc[k % P_.acc.length]; tag(g, x + 6, ty + 6, n, c, null, i === 2);
      T(g, ["-6.0", "-9.2", "-3.1", "-14", "-11"][i], x + 108, ty + th - 8, P_.dim, 9, { a: "right" });
      const cx0 = x + 120 + (i % 2) * 40, cw = w - 140 - (i % 3) * 60; g.save(); g.beginPath(); g.rect(cx0, ty + 3, cw, th - 6); g.clip();
      g.fillStyle = A(c, 0.08); g.fillRect(cx0, ty + 3, cw, th - 6); g.fillStyle = c; g.fillRect(cx0, ty + 3, cw, 1);
      const sub = { ...P_, ink: c }; if (style === "dots") VIZ.waveDots(g, cx0, ty + 6, cw, th - 10, sub); else if (style === "false") VIZ.waveFalse(g, cx0, ty + 4, cw, th - 8, P_); else VIZ.waveBars(g, cx0, ty + 6, cw, th - 10, { ...sub, hot: "transparent" });
      g.restore(); g.fillStyle = P_.line; g.fillRect(x, ty + th, w, 1); });
    const ph = x + 120 + (w - 120) * 0.47; g.fillStyle = P_.ink; g.fillRect(ph, y, 1, h); g.beginPath(); g.moveTo(ph - 5, y); g.lineTo(ph + 6, y); g.lineTo(ph + 0.5, y + 7); g.fill();
    scaleBar(g, x + w - 120, y + h - 10, 60, "1 BAR", P_.dim);
  }
  function mixer(g, x, y, w, h, P_) {
    frame(g, x, y, w, h, P_, { k: 10, title: "MIX", code: "05 CH" });
    const n = 6, sw = (w - 20) / n; ["kick", "bass", "vox", "pad", "hats", "main"].forEach((nm, i) => { const sx = x + 10 + i * sw, c = i === 5 ? P_.ink : P_.acc[(i + 1) % P_.acc.length];
      g.strokeStyle = P_.line; g.strokeRect(sx + 0.5, y + 34.5, sw - 6, h - 44);
      dot(g, nm.slice(0, 4), sx + 5, y + 40, 1.2, c, "square");
      const mh = h - 110, my = y + 58; for (let s = 0; s < 30; s++) { const v = [0.7, 0.62, 0.8, 0.45, 0.55, 0.78][i], on = s < 30 * v, yy = my + mh - (s + 1) * (mh / 30); g.fillStyle = on ? (s > 25 ? P_.hot : c) : A(c, 0.06); g.fillRect(sx + 5, yy, 5, mh / 30 - 1.5); g.fillRect(sx + 12, yy, 5, mh / 30 - 1.5); }
      const fy = my + mh * (1 - [0.72, 0.65, 0.78, 0.5, 0.6, 0.75][i]); g.fillStyle = P_.text; g.fillRect(sx + 22, fy - 2, sw - 32, 4); g.fillStyle = P_.line; g.fillRect(sx + 22 + (sw - 32) / 2, my, 1, mh);
      T(g, ["-6.0", "-9.2", "-3.1", "-14", "-11", "-0.3"][i], sx + (sw - 6) / 2, y + h - 34, P_.text, 9, { a: "center" });
      ["M", "S"].forEach((b, k) => { g.strokeStyle = k === 1 && i === 2 ? P_.ink : P_.line; g.strokeRect(sx + 5.5 + k * ((sw - 16) / 2), y + h - 26.5, (sw - 20) / 2, 14); T(g, b, sx + 5 + k * ((sw - 16) / 2) + (sw - 20) / 4, y + h - 16, k === 1 && i === 2 ? P_.ink : P_.dim, 9, { a: "center", w: 700 }); }); });
  }
  function eqPanel(g, x, y, w, h, P_) {
    frame(g, x, y, w, h, P_, { k: 12, notch: true, brackets: true, title: "EQ 01", code: "8 BANDS · 0 LAT" });
    const dx = x + 12, dy = y + 34, dw = w - 24, dh = h - 92; g.fillStyle = P_.well; g.fillRect(dx, dy, dw, dh);
    for (const f of [100, 1000, 10000]) { const gx = fx(f, dx, dw); g.fillStyle = A(P_.text, 0.12); g.fillRect(gx, dy, 1, dh); T(g, f >= 1000 ? f / 1000 + "k" : String(f), gx + 3, dy + dh - 4, P_.dim, 8); }
    g.fillStyle = A(P_.text, 0.2); g.fillRect(dx, dy + dh / 2, dw, 1);
    VIZ.spectrumDots(g, dx, dy, dw, dh, P_);
    BANDS.forEach((b, i) => { if (b.t === "hp") return; const hx = fx(b.f, dx, dw), hy = dy + dh / 2 - b.g * (dh / 40), sel = i === 2; g.strokeStyle = sel ? P_.hot : P_.ink; g.lineWidth = 1.5; g.beginPath(); g.moveTo(hx, hy - 7); g.lineTo(hx + 7, hy); g.lineTo(hx, hy + 7); g.lineTo(hx - 7, hy); g.closePath(); g.fillStyle = sel ? P_.hot : P_.well; g.fill(); g.stroke();
      if (sel) { tag(g, hx + 12, hy - 22, "380hz -4.5db q1.4", P_.hot); } });
    // controls: big dot readouts
    const cy = y + h - 50; [["freq", "380"], ["gain", "-4.5"], ["q", "1.40"], ["out", "0.0"]].forEach(([l, v], i) => { const cx = dx + i * (dw / 4); T(g, l, cx, cy + 6, P_.dim, 9, { t: 1.5 }); dot(g, v, cx, cy + 14, Math.min(2.6, dw / 4 / 32), i === 1 ? P_.hot : P_.ink, "round"); });
  }
  function compPanel(g, x, y, w, h, P_) {
    frame(g, x, y, w, h, P_, { k: 12, notch: true, brackets: true, title: "COMP 02", code: "SC KICK" });
    const dx = x + 12, dy = y + 34, dh = h - 92; const tw = Math.min(dh, (w - 24) * 0.55); g.fillStyle = P_.well; g.fillRect(dx, dy, tw, tw);
    for (let i = 1; i < 6; i++) { g.fillStyle = A(P_.text, 0.06); g.fillRect(dx + i * tw / 6, dy, 1, tw); g.fillRect(dx, dy + i * tw / 6, tw, 1); }
    const thr = -18, r = 4, map = (d) => (d < thr ? d : thr + (d - thr) / r); const pts = []; for (let i = 0; i <= 60; i++) { const d = -60 + i; pts.push([dx + (i / 60) * tw, dy + tw - ((map(d) + 60) / 60) * tw]); }
    glow(g, P_.ink, 8, () => { line(g, pts); g.strokeStyle = P_.ink; g.lineWidth = 1.6; g.stroke(); });
    const hx = dx + tw + 10, hw = w - (hx - x) - 12; VIZ.grOrb(g, hx, dy, hw, dh, P_);
    const cy = y + h - 50; [["thresh", "-18"], ["ratio", "4:1"], ["atk", "3.0"], ["rel", "80"], ["gr", "-6.2"]].forEach(([l, v], i) => { const cx = dx + i * ((w - 24) / 5); T(g, l, cx, cy + 6, P_.dim, 9, { t: 1.5 }); dot(g, v, cx, cy + 14, Math.min(2.4, (w - 24) / 5 / 28), i === 4 ? P_.hot : P_.ink, "round"); });
  }
  function tunePanel(g, x, y, w, h, P_) { frame(g, x, y, w, h, P_, { k: 12, notch: true, brackets: true, title: "TUNE 07", code: "C MAJ · HARD" }); const dx = x + 12, dy = y + 34; g.fillStyle = P_.well; g.fillRect(dx, dy, w - 24, h - 80); VIZ.pitchTrail(g, dx + 4, dy + 4, w - 32, h - 88, P_);
    const cy = y + h - 38; [["retune", "0"], ["human", "30"], ["formant", "0"], ["mix", "100"]].forEach(([l, v], i) => { const cx = dx + i * ((w - 24) / 4); T(g, l, cx, cy, P_.dim, 9, { t: 1.5 }); dot(g, v, cx, cy + 8, Math.min(2.2, (w - 24) / 4 / 22), P_.ink, "round"); }); }
  function shaperPanel(g, x, y, w, h, P_) { frame(g, x, y, w, h, P_, { k: 12, notch: true, brackets: true, title: "SHAPE 08", code: "1 BAR · VOL" }); const dx = x + 12, dy = y + 34; g.fillStyle = P_.well; g.fillRect(dx, dy, w - 24, h - 46); VIZ.lfoOrbit(g, dx, dy, w - 24, h - 46, P_); }
  function cmdK(g, x, y, w, h, P_) {
    g.fillStyle = A(P_.bg, 0.6); g.fillRect(0, 0, g.canvas.width, g.canvas.height);
    frame(g, x, y, w, h, P_, { k: 14, notch: true, brackets: true, fill: A(P_.panel, 0.96) });
    g.strokeStyle = P_.ink; g.strokeRect(x + 14.5, y + 14.5, w - 29, 30); T(g, "> comp", x + 24, y + 34, P_.text, 13, { u: false }); g.fillStyle = P_.ink; g.fillRect(x + 84, y + 21, 7, 16);
    const rows = [["#", "Compressor", "device · built-in", true], [">", "Compress selection", "action"], ["@", "comp bus", "track 07"], ["s:", "comp_snare_04.wav", "sample · 2.1 s"], ["#", "Multiband", "device · built-in"]];
    rows.forEach(([p, n, d, sel], i) => { const ry = y + 56 + i * 26; if (sel) { g.fillStyle = P_.ink; g.fillRect(x + 14, ry, w - 28, 24); }
      T(g, p, x + 24, ry + 16, sel ? P_.bg : P_.dim, 11, { w: 700 }); T(g, n, x + 50, ry + 16, sel ? P_.bg : P_.text, 12, { u: false, f: GROT, w: 600 }); T(g, d, x + w - 24, ry + 16, sel ? P_.bg : P_.dim, 9, { a: "right", t: 1 }); });
    // orb launcher alternative
    const ox = x + w + 90, oy = y + h / 2; contourOrb(g, ox, oy, 34, P_); for (let k = 0; k < 8; k++) { const a = (k / 8) * Math.PI * 2 - Math.PI / 2; g.fillStyle = k === 1 ? P_.ink : P_.text; g.beginPath(); g.arc(ox + Math.cos(a) * 62, oy + Math.sin(a) * 62, k === 1 ? 4 : 2, 0, 7); g.fill(); if (k === 1) tag(g, ox + Math.cos(a) * 62 + 8, oy + Math.sin(a) * 62 - 7, "comp", P_.ink); }
    T(g, "orb launcher: hold + drag toward a tool", ox - 80, oy + 90, P_.dim, 9, { u: false, t: 0.5 });
  }
  function drawWorkdesk(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h);
    g.save(); g.globalAlpha = 0.35; dotOutline(g, "3DAW", w - 560, h - 210, 22, A(P_.ink, 0.25)); g.restore();
    topBar(g, 0, 0, w, P_);
    // browser
    frame(g, 8, 44, 170, h - 52, P_, { k: 0, title: "BROWSE", code: "LOCAL" }); ["drums", "bass", "vocals", "fx", "online"].forEach((n, i) => tag(g, 18, 80 + i * 24, n, i === 4 ? P_.hot : P_.acc[(i + 1) % 6], [12, 7, 4, 30, 0][i] || null, i === 2));
    VIZ.specimenGraph(g, 14, 220, 158, 150, P_);
    arrangement(g, 186, 44, w - 186 - 268, 330, P_); mixer(g, w - 262, 44, 254, 330, P_);
    const ry = 382, rh = h - ry - 8, rw = (w - 186 - 8) / 4 - 6;
    eqPanel(g, 186, ry, rw, rh, P_); compPanel(g, 186 + (rw + 8), ry, rw, rh, P_); tunePanel(g, 186 + 2 * (rw + 8), ry, rw, rh, P_); shaperPanel(g, 186 + 3 * (rw + 8), ry, rw, rh, P_);
    statusLine(g, 192, h - 2, [], P_);
  }
  function drawPanel(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h); const k = cv.dataset.panel;
    if (k === "eq") eqPanel(g, 8, 8, w - 16, h - 16, P_); if (k === "comp") compPanel(g, 8, 8, w - 16, h - 16, P_); if (k === "tune") tunePanel(g, 8, 8, w - 16, h - 16, P_); if (k === "shaper") shaperPanel(g, 8, 8, w - 16, h - 16, P_);
    if (k === "mixer") mixer(g, 8, 8, w - 16, h - 16, P_); if (k === "arrange") arrangement(g, 8, 8, w - 16, h - 16, P_); if (k === "top") topBar(g, 0, 8, w, P_);
    if (k === "cmdk") { falseField(g, 0, 0, w, h, P_.field, 6); cmdK(g, 30, 30, 380, h - 60, P_); }
    if (k === "rack") { const dw = (w - 16 - 3 * 8) / 4; eqPanel(g, 8, 8, dw, h - 16, P_); compPanel(g, 8 + dw + 8, 8, dw, h - 16, P_); tunePanel(g, 8 + 2 * (dw + 8), 8, dw, h - 16, P_); shaperPanel(g, 8 + 3 * (dw + 8), 8, dw, h - 16, P_); }
  }
  function drawViz(cv) { const { g, w, h } = setup(cv), P_ = P(); g.fillStyle = P_.bg; g.fillRect(0, 0, w, h); g.fillStyle = P_.well; g.fillRect(6, 6, w - 12, h - 12); g.save(); g.beginPath(); g.rect(6, 6, w - 12, h - 12); g.clip(); VIZ[cv.dataset.viz](g, 12, 12, w - 24, h - 24, P_); g.restore(); }

  const DRAW = { logos: drawLogos, typedots: drawTypeDots, shapes: drawShapes, textures: drawTextures, cursors: drawCursors, icons: drawIcons, workdesk: drawWorkdesk, panel: drawPanel, viz: drawViz };
  function swatches() { document.querySelectorAll("[data-swatches]").forEach((host) => { const P_ = PAL[host.dataset.swatches]; const keys = ["bg", "panel", "well", "line", "ink", "ink2", "text", "dim", "hot", "cool"];
    host.innerHTML = `<h4>${P_.name}</h4><div class="swrow">` + keys.map((k) => `<div class="sw"><i style="background:${P_[k]}"></i><b>${k}</b><code>${P_[k]}</code></div>`).join("") + P_.acc.map((c, i) => `<div class="sw"><i style="background:${c}"></i><b>acc.${i}</b><code>${c}</code></div>`).join("") + "</div>"; }); }
  function render() { document.querySelectorAll("canvas[data-draw]").forEach((cv) => DRAW[cv.dataset.draw](cv)); swatches(); document.documentElement.style.setProperty("--bg", P().bg); document.documentElement.style.setProperty("--ink", P().ink); document.documentElement.style.setProperty("--text", P().text); document.documentElement.style.setProperty("--dim", P().dim); document.documentElement.style.setProperty("--line", P().line); document.documentElement.style.setProperty("--panel", P().panel); }
  window.addEventListener("DOMContentLoaded", () => {
    document.querySelectorAll("[data-pal]").forEach((b) => b.addEventListener("click", () => { PK = b.dataset.pal; document.querySelectorAll("[data-pal]").forEach((x) => x.setAttribute("aria-pressed", x === b)); render(); }));
    render(); if (document.fonts && document.fonts.ready) document.fonts.ready.then(render);
  });
})();
