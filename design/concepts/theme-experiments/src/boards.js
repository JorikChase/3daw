// D95 theme experiments: one renderer, four directions. Canvas 2D, no assets, still frames (D36).
// Every board draws the same four panels from the same data: arrangement, mixer, piano roll and the
// drum rack (pads + step lanes). Only the direction object changes.
(function () {
  "use strict";
  const D = window.DIR;
  const DPR = Math.min(2, window.devicePixelRatio || 1);
  function rgb(h) { h = h.replace("#", ""); return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16)); }
  function A(h, a) { const [r, g, b] = rgb(h); return `rgba(${r},${g},${b},${a})`; }
  function mix(a, b, t) { const x = rgb(a), y = rgb(b); return "#" + x.map((v, i) => Math.round(v + (y[i] - v) * t).toString(16).padStart(2, "0")).join(""); }
  let seed = 3; const rnd = () => ((seed = (seed * 16807) % 2147483647) / 2147483647);
  const n1 = (x, s) => { const i = Math.floor(x), f = x - i, h = (n) => { const v = Math.sin((n + s * 131.7) * 12.9898) * 43758.5453; return v - Math.floor(v); }; const u = f * f * (3 - 2 * f); return h(i) * (1 - u) + h(i + 1) * u; };
  const FONT = (s, w) => `${w || 500} ${s}px ${D.font}`;
  function T(g, s, x, y, c, size, w, a) { g.font = FONT(size, w); g.fillStyle = c; g.textAlign = a || "left"; g.fillText(s, x, y); }
  function rr(g, x, y, w, h, r) { g.beginPath(); g.roundRect(x, y, w, h, Math.min(r, w / 2, h / 2)); }
  // a control / clip / pad surface in the direction's material: flat, soft (tinted top light) or bevel
  function surf(g, x, y, w, h, r, col, o) {
    o = o || {};
    rr(g, x, y, w, h, r);
    if (D.material === "bevel") {
      const gr = g.createLinearGradient(0, y, 0, y + h); gr.addColorStop(0, mix(col, "#ffffff", 0.22)); gr.addColorStop(0.5, col); gr.addColorStop(1, mix(col, "#000000", 0.22)); g.fillStyle = gr;
    } else if (D.material === "soft") {
      const gr = g.createLinearGradient(0, y, 0, y + h); gr.addColorStop(0, mix(col, "#ffffff", 0.08)); gr.addColorStop(1, col); g.fillStyle = gr;
    } else g.fillStyle = col;
    g.fill();
    if (o.stroke) { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, r); g.strokeStyle = o.stroke; g.lineWidth = 1; g.stroke(); }
    if (D.material === "bevel" && !o.flat) { rr(g, x + 1, y + 1, w - 2, Math.max(2, h * 0.42), Math.max(0, r - 1)); g.fillStyle = "rgba(255,255,255,0.10)"; g.fill(); }
    if (o.shadow && D.shadow) { g.save(); g.globalCompositeOperation = "destination-over"; g.shadowColor = D.shadow; g.shadowBlur = 8; g.shadowOffsetY = 2; rr(g, x, y, w, h, r); g.fillStyle = col; g.fill(); g.restore(); }
  }
  function panel(g, x, y, w, h, title) {
    const C = D.c;
    rr(g, x, y, w, h, D.r.panel); g.fillStyle = C.panel; g.fill();
    if (D.c.panelLine) { rr(g, x + 0.5, y + 0.5, w - 1, h - 1, D.r.panel); g.strokeStyle = C.panelLine; g.stroke(); }
    g.save(); rr(g, x, y, w, h, D.r.panel); g.clip(); g.fillStyle = C.header; g.fillRect(x, y, w, 24); g.restore();
    T(g, title, x + 12, y + 16, C.text2, 11, 600);
    return { x: x + 8, y: y + 32, w: w - 16, h: h - 40 };
  }
  const wav = (i, s) => { const env = 0.22 + 0.78 * Math.exp(-((i % 40) / 10)); return env * (0.5 + 0.5 * n1(i * 0.6, s)); };

  function transport(g, x, y, w) {
    const C = D.c;
    surf(g, x, y, w, 40, D.r.panel, C.panel, { stroke: C.panelLine });
    const keys = [["▶", C.play, true], ["■", C.text2], ["●", C.rec]];
    keys.forEach(([s, c, on], i) => { surf(g, x + 10 + i * 40, y + 7, 34, 26, D.r.ctl, on ? c : C.raised, { shadow: true }); T(g, s, x + 27 + i * 40, y + 25, on ? C.onAccent : c, 13, 700, "center"); });
    surf(g, x + 140, y + 7, 120, 26, D.r.ctl, C.inset); T(g, "33 . 2 . 4", x + 200, y + 25, C.text, 14, 600, "center");
    surf(g, x + 268, y + 7, 90, 26, D.r.ctl, C.inset); T(g, "124.00", x + 313, y + 25, C.text, 14, 600, "center");
    surf(g, x + 366, y + 7, 60, 26, D.r.ctl, C.accent, { shadow: true }); T(g, "LOOP", x + 396, y + 24, C.onAccent, 11, 700, "center");
    ["Arrange + Session", "Patterns + Playlist", "Edit + Mix"].forEach((s, i) => { const on = i === 0; surf(g, x + 460 + i * 150, y + 8, 142, 24, D.r.pill, on ? C.accentSoft : C.raised); T(g, s, x + 531 + i * 150, y + 24, on ? C.text : C.text2, 11, on ? 600 : 500, "center"); });
    surf(g, x + w - 130, y + 8, 118, 24, D.r.pill, C.raised); T(g, "⌘K  Search", x + w - 71, y + 24, C.text2, 11, 500, "center");
  }

  const TR = [["Drums", 0], ["Bass", 1], ["Keys", 2], ["Vox", 3], ["Pad", 4], ["FX", 5]];
  function arrangement(g, x, y, w, h) {
    const C = D.c, P = panel(g, x, y, w, h, "Arrangement");
    const hw = 170, th = (P.h - 22) / TR.length, lx = P.x + hw + 6, lw = P.w - hw - 6, bw = lw / 16;
    for (let b = 0; b <= 16; b++) { g.fillStyle = b % 4 ? C.grid : C.gridBar; g.fillRect(lx + b * bw, P.y, 1, P.h); if (b % 4 === 0) T(g, String(33 + b / 4), lx + b * bw + 3, P.y + 12, C.text3, 10, 500); }
    TR.forEach(([n, ci], i) => {
      const ty = P.y + 18 + i * th, col = D.clips[ci];
      surf(g, P.x, ty + 2, hw, th - 4, D.r.ctl, C.raised);
      rr(g, P.x + 6, ty + 8, 6, th - 16, 3); g.fillStyle = col; g.fill();
      T(g, n, P.x + 20, ty + 20, C.text, 12, 600);
      ["M", "S"].forEach((s, k) => { const on = (i === 3 && k === 1); surf(g, P.x + hw - 58 + k * 26, ty + 8, 22, 18, D.r.ctl, on ? C.solo : C.inset); T(g, s, P.x + hw - 47 + k * 26, ty + 21, on ? C.onAccent : C.text2, 10, 700, "center"); });
      rr(g, P.x + 20, ty + th - 14, hw - 84, 4, 2); g.fillStyle = C.inset; g.fill(); rr(g, P.x + 20, ty + th - 14, (hw - 84) * (0.55 + i * 0.05), 4, 2); g.fillStyle = mix(col, C.text, 0.25); g.fill();
      g.fillStyle = i % 2 ? C.lane : C.lane2; g.fillRect(lx, ty + 1, lw, th - 2);
      const clips = { 0: [[0, 4], [4, 4], [8, 4], [12, 4]], 1: [[0, 8], [8, 8]], 2: [[2, 6], [10, 6]], 3: [[4, 4], [12, 3]], 4: [[0, 16]], 5: [[7, 1], [15, 1]] }[i];
      clips.forEach(([s0, ln], k) => {
        const cx = lx + s0 * bw + 1.5, cw = ln * bw - 3, cy = ty + 4, ch = th - 8;
        surf(g, cx, cy, cw, ch, D.r.clip, mix(col, C.lane, D.clipTint), { stroke: A(col, 0.9) });
        g.save(); rr(g, cx, cy, cw, ch, D.r.clip); g.clip();
        g.fillStyle = col; g.fillRect(cx, cy, cw, 14); T(g, n.toLowerCase() + (ln >= 2 ? " " + (k + 1) : ""), cx + 6, cy + 11, C.onClip, 10, 600);
        if (i === 2) { for (let q = 0; q < 10; q++) { rr(g, cx + 6 + q * (cw - 12) / 10, cy + 18 + ((q * 7) % 5) * (ch - 24) / 6, (cw - 12) / 12, 4, 2); g.fillStyle = A(col, 0.9); g.fill(); } }
        else for (let p = 0; p < cw - 4; p += 2) { const a = wav(p * 0.25 + k * 9, i + 1) * (ch - 22) / 2; g.fillStyle = A(mix(col, "#ffffff", D.light ? 0 : 0.2), D.light ? 0.85 : 0.75); g.fillRect(cx + 2 + p, cy + 16 + (ch - 18) / 2 - a, 1.4, a * 2); }
        g.restore();
      });
    });
    const ph = lx + 5.4 * bw; g.fillStyle = C.accent; g.fillRect(ph, P.y, 2, P.h); g.beginPath(); g.moveTo(ph - 6, P.y); g.lineTo(ph + 8, P.y); g.lineTo(ph + 1, P.y + 9); g.fill();
  }

  function mixer(g, x, y, w, h) {
    const C = D.c, P = panel(g, x, y, w, h, "Mixer");
    const n = TR.length + 1, sw = (P.w - (n - 1) * 8) / n;
    TR.concat([["Main", -1]]).forEach(([nm, ci], i) => {
      const sx = P.x + i * (sw + 8), col = ci < 0 ? C.accent : D.clips[ci];
      surf(g, sx, P.y, sw, P.h, D.r.panel, C.raised, { stroke: C.panelLine });
      rr(g, sx + 6, P.y + 6, sw - 12, 6, 3); g.fillStyle = col; g.fill();
      T(g, nm, sx + sw / 2, P.y + 28, C.text, 12, 600, "center");
      // pan knob
      const kx = sx + sw / 2, ky = P.y + 52, kr = 13;
      g.beginPath(); g.arc(kx, ky, kr, 0, 7); g.fillStyle = C.inset; g.fill();
      g.beginPath(); g.arc(kx, ky, kr - 2, Math.PI * 0.75, Math.PI * 2.25); g.strokeStyle = C.track; g.lineWidth = 3; g.lineCap = "round"; g.stroke();
      const pv = [0, -0.3, 0.2, 0, 0.4, -0.5, 0][i], a = Math.PI * 1.5 + pv * Math.PI * 0.75;
      g.beginPath(); g.arc(kx, ky, kr - 2, Math.min(a, Math.PI * 1.5), Math.max(a, Math.PI * 1.5)); g.strokeStyle = col; g.stroke();
      ["M", "S"].forEach((s, k) => { surf(g, sx + sw / 2 - 25 + k * 26, P.y + 76, 22, 18, D.r.ctl, C.inset); T(g, s, sx + sw / 2 - 14 + k * 26, P.y + 89, C.text2, 10, 700, "center"); });
      // fader + meter
      const fy = P.y + 104, fh = P.h - 140;
      rr(g, sx + sw / 2 - 18, fy, 4, fh, 2); g.fillStyle = C.inset; g.fill();
      const lv = [0.78, 0.66, 0.6, 0.84, 0.5, 0.36, 0.88][i];
      [0, 1].forEach((c) => { rr(g, sx + sw / 2 + 6 + c * 7, fy, 5, fh, 2.5); g.fillStyle = C.inset; g.fill(); const mh = fh * (lv - c * 0.04); const gr = g.createLinearGradient(0, fy + fh, 0, fy); gr.addColorStop(0, C.meter[0]); gr.addColorStop(0.75, C.meter[1]); gr.addColorStop(1, C.meter[2]); rr(g, sx + sw / 2 + 6 + c * 7, fy + fh - mh, 5, mh, 2.5); g.fillStyle = gr; g.fill(); });
      const fpos = fy + fh * (1 - [0.7, 0.62, 0.66, 0.74, 0.58, 0.5, 0.72][i]);
      surf(g, sx + sw / 2 - 30, fpos - 8, 28, 16, D.r.ctl, mix(C.raised, C.text, 0.35), { shadow: true });
      g.fillStyle = col; g.fillRect(sx + sw / 2 - 26, fpos - 1, 20, 2);
      T(g, ["-3.2", "-6.0", "-4.8", "-1.9", "-8.4", "-12", "-0.3"][i], sx + sw / 2, P.y + P.h - 10, C.text2, 11, 500, "center");
    });
  }

  function pianoRoll(g, x, y, w, h) {
    const C = D.c, P = panel(g, x, y, w, h, "Piano roll · Keys");
    const kw = 44, rows = 18, rh = (P.h - 50) / rows, gx = P.x + kw + 4, gw = P.w - kw - 4;
    for (let r = 0; r < rows; r++) {
      const key = 71 - r, blk = [1, 3, 6, 8, 10].includes(key % 12), ky = P.y + r * rh;
      rr(g, P.x, ky + 0.5, kw - (blk ? 14 : 0), rh - 1, Math.min(3, D.r.ctl)); g.fillStyle = blk ? C.keyBlack : C.keyWhite; g.fill();
      if (key % 12 === 0) T(g, "C" + (Math.floor(key / 12) - 1), P.x + kw - 4, ky + rh - 3, C.keyLabel, 9, 600, "right");
      g.fillStyle = blk ? C.rowBlack : C.rowWhite; g.fillRect(gx, ky, gw, rh); g.fillStyle = C.grid; g.fillRect(gx, ky + rh - 0.5, gw, 0.5);
    }
    for (let b = 0; b <= 16; b++) { g.fillStyle = b % 4 ? C.grid : C.gridBar; g.fillRect(gx + b * gw / 16, P.y, 1, rows * rh); }
    // button-like notes (D93): rounded, colourful by pitch class, a top highlight and a pressed one
    const notes = [[0, 2, 67], [0, 2, 64], [0, 2, 60], [2, 1, 69], [3, 1, 67], [4, 2, 65], [4, 2, 62], [4, 2, 58], [6, 2, 64], [8, 3, 67], [8, 3, 64], [8, 3, 60], [11, 1, 71], [12, 2, 69], [12, 2, 65], [14, 2, 62], [14, 1, 67], [15, 1, 69]];
    notes.forEach(([s, l, k], i) => {
      const r = 71 - k; if (r < 0 || r >= rows) return;
      const nx = gx + s * gw / 16 + 1.5, nw = l * gw / 16 - 3, ny = P.y + r * rh + 1.5, nh = rh - 3;
      const col = D.pitch[k % 12], pressed = i === 9, sel = i === 9 || i === 10;
      surf(g, nx, ny + (pressed ? 1 : 0), nw, nh, D.r.note, col, { shadow: !pressed, flat: pressed });
      if (sel) { rr(g, nx - 1.5, ny - 1.5, nw + 3, nh + 3, D.r.note + 1.5); g.strokeStyle = C.focus; g.lineWidth = 1.5; g.stroke(); }
      if (nw > 26) T(g, ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"][k % 12], nx + 6, ny + nh / 2 + 4, C.onNote, 10, 700);
    });
    // velocity lane: rounded bars
    const vy = P.y + rows * rh + 8, vh = P.h - rows * rh - 10;
    rr(g, gx, vy, gw, vh, D.r.ctl); g.fillStyle = C.inset; g.fill();
    notes.forEach(([s, l, k], i) => { const v = 0.45 + 0.5 * n1(i, 4); const bx = gx + s * gw / 16 + 4 + (i % 3) * 4; rr(g, bx, vy + vh - vh * v, 6, vh * v - 2, 3); g.fillStyle = D.pitch[k % 12]; g.fill(); });
  }

  function drumRack(g, x, y, w, h) {
    const C = D.c, P = panel(g, x, y, w, h, "Drum rack");
    const names = ["Kick", "Snare", "Clap", "Rim", "CH", "OH", "Tom L", "Tom H", "Perc", "Shk", "Crash", "Ride", "FX 1", "FX 2", "Vox", "Sub"];
    const pw = Math.min((P.w * 0.42 - 3 * 8) / 4, (P.h - 3 * 8) / 4);
    names.forEach((n, i) => {
      const cx = i % 4, cy = 3 - Math.floor(i / 4), px = P.x + cx * (pw + 8), py = P.y + cy * (pw + 8), col = D.pads[i % D.pads.length];
      const hot = i === 0 || i === 4, sel = i === 1;
      surf(g, px, py + (hot ? 1.5 : 0), pw, pw, D.r.pad, hot ? col : mix(col, C.panel, D.padRest), { shadow: !hot, flat: hot, stroke: sel ? C.focus : null });
      T(g, n, px + 8, py + 16 + (hot ? 1.5 : 0), hot ? C.onNote : C.text, 11, 700);
      T(g, "C" + (1 + Math.floor((36 + i) / 12) - 1) + "·" + (36 + i), px + 8, py + pw - 8, hot ? C.onNote : C.text3, 9, 500);
    });
    // step lanes
    const sx = P.x + 4 * (pw + 8) + 12, sw = P.x + P.w - sx, lanes = ["Kick", "Snare", "CH", "OH", "Clap", "Perc"], lh = (P.h - 10) / lanes.length;
    const pat = ["1000100010001000", "0000100000001000", "1010101010101011", "0010001000100010", "0000100001001000", "0001000000100100"];
    lanes.forEach((ln, li) => {
      const ly = P.y + li * lh, col = D.pads[[0, 1, 4, 5, 2, 8][li] % D.pads.length];
      T(g, ln, sx, ly + lh / 2 + 4, C.text2, 11, 600);
      const cw = (sw - 56) / 16;
      for (let s = 0; s < 16; s++) {
        const on = pat[li][s] === "1", bx = sx + 52 + s * cw;
        surf(g, bx + 1.5, ly + 4, cw - 3, lh - 8, D.r.step, on ? col : (Math.floor(s / 4) % 2 ? C.stepOff2 : C.stepOff), { shadow: on });
        if (s === 5) { rr(g, bx + 0.5, ly + 3, cw - 1, lh - 6, D.r.step + 1); g.strokeStyle = C.focus; g.lineWidth = 1.5; g.stroke(); }
      }
    });
  }

  function swatches() {
    const host = document.getElementById("sw"); if (!host) return;
    const keys = Object.entries(D.c).filter(([k, v]) => typeof v === "string" && v.startsWith("#"));
    host.innerHTML = keys.map(([k, v]) => `<div class="s"><i style="background:${v}"></i><b>${k}</b><code>${v}</code></div>`).join("") +
      D.clips.map((v, i) => `<div class="s"><i style="background:${v}"></i><b>clip.${i}</b><code>${v}</code></div>`).join("");
  }

  function draw() {
    const cv = document.getElementById("board"); const w = 1560, h = 1290;
    cv.width = w * DPR; cv.height = h * DPR; cv.style.width = w + "px"; cv.style.height = h + "px";
    const g = cv.getContext("2d"); g.setTransform(DPR, 0, 0, DPR, 0, 0);
    g.fillStyle = D.c.bg; g.fillRect(0, 0, w, h);
    transport(g, 12, 12, w - 24);
    arrangement(g, 12, 62, 1010, 520);
    mixer(g, 1030, 62, w - 1042, 520);
    pianoRoll(g, 12, 590, 760, 690);
    drumRack(g, 780, 590, w - 792, 690);
    swatches();
  }
  window.addEventListener("DOMContentLoaded", () => { draw(); if (document.fonts) document.fonts.ready.then(draw); });
})();
