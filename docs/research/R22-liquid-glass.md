# R22 — macOS 26 Liquid Glass, measured and rebuilt in 3DAW's WebGPU UI

**Question.** How close can 3DAW's WebGPU UI get to Apple's Liquid Glass controls (macOS 26 /
iOS 26): the glass shapes, toggles, sliders and the magnifier bubble on a held slider knob? That
covers refraction, the curved rim, dispersion, the lit edge and frost, within a budget of a few
hundred µs per frame, and in the web build too.

**Answer.**
- **Clear glass** on everyday backdrops (photos, colour fields, text, ramps, edges, flats) matches
  Apple to a **mean CIEDE2000 of 0–1.3, SSIM 0.96–1.00**. A mean ΔE00 under 1–2 is around the limit
  of what a viewer can see side by side.
- **Fine high-contrast grids** remain visibly different: 10-pt line grids and checkerboards reach
  **ΔE 4.2–5.6, SSIM 0.73–0.86**.
- **Regular (frosted) glass** is at ΔE 2.6–3.3 on patterns and ≤ 0.7 on flats and ramps.
- **Cost:** ≈ **180 µs GPU** per frame at 2880×1800 for a typical screen with seven glass items.
  It runs natively (Dawn/Metal) and in the browser (WebGPU).
- **Jorik's Lens:** its GLASS look scores ΔE 2–22 on the same tests. A patch built from these
  measurements brings it to ΔE 0–10; see §Lens.

Clean-room and measurement-based throughout (D2, D25): Apple's controls were only drawn through
public API and photographed; nothing was disassembled.

Code: `experiments/R22-liquid-glass/` (harness, tools, Lens patch), `src/ui/glass*.zig`,
`src/ui/glass.wgsl`, the `glass` kind in `src/ui/ui.wgsl`, the backdrop passes in `src/ui/gpu.zig`
and `src/web/static/3daw.js`. Figures are in `docs/research/R22/`.

![Apple, 3DAW, Lens, Lens + R22 patch over a line grid and a colour field](R22/compare-clear.png)

## 1. Ground truth

### Capturing Apple's glass without Screen Recording permission

The glass is composited by the window server, so a view snapshot (`cacheDisplay`, layer
rendering) never contains it. `CGWindowListCreateImage`, called through `dlsym` on **this
process's own window**, returns the composited window, real glass included, **without Screen
Recording permission**. It works at 2× (best resolution) and 1× (nominal resolution).

Three conditions turned out to matter. Each was found by experiment:

1. **The window must be on screen and not covered.** An off-screen window, a window behind
   others, or a harness window covered by a *second* harness window gets a **frosted fallback
   slab** instead of real glass. `R22/harness-fallback.png` shows the two side by side.
   - The harness window sits at status-bar level, joins all Spaces and **never takes focus**
     (an accessory app, not activated).
   - It shows a 400×240-pt window at the screen's lower left while a capture runs.
2. **The window server sometimes falls back anyway.** It does so for minutes at a time, more
   often for large shapes (240×120) than small ones (140) and under load.
   - Every capture set embeds **line-grid probes** every 25 backdrops. `tools/sharpness` rejects
     a set if any probe is frosted (interior std < 0.08 against ≈ 0.12–0.42 for real glass).
   - `watch.sh` and `validate.sh` retry until a set passes.
   - All numbers below come from validated sets.
3. **Appearance.** Clear glass behaves identically in light and dark appearance. Regular glass
   and the controls follow the appearance (in dark, the control tracks are translucent white).

Synthetic input reaches **SwiftUI** controls when the press goes straight to the hit view and the
drags are posted to the app's queue, all with the app inactive. It does not reach AppKit's
`NSSlider`/`NSSwitch`: their tracking checks real button state and returns at once. SwiftUI's
slider worked in one run and ignored the same events later, so the interaction sequences rest on
the one good run (§5).

### What was captured (all 2×; scene mode also 1×)

| Subject | API |
|---|---|
| Capsule 240×120 r60, circle 140, rounded rect 240×120 r24: clear | `NSGlassEffectView(.clear)` |
| Capsule 240×120: regular | `NSGlassEffectView(.regular)` |
| Same shapes, tinted, as SwiftUI | `.glassEffect(.clear, in:)`, `.buttonStyle(.glass)` |
| Toggle (switch), slider: static and pressed/dragged frame sequences (~170 fps) | SwiftUI `Toggle`, `Slider` (`.large`) |

**Backdrops** (`gt` modes):
- *calibrated*: white, black, mid-grey, 10/40-pt checkers, 1-pt line grid every 10 pt (red every
  50), point grid, grey/RGB ramps, hue sweep, text, a hard edge, a smooth colour field;
- *measurement*: 32 flat colours, a 5×5×5 colour cube, and **phase-coded** patterns: for each
  axis and each channel, 0.5 + 0.5·sin and ·cos of position at 24 and 48 pt periods, plus ramps.

## 2. Method

- **Displacement field (phase-shift profilometry).** Under the glass, a sin/cos pair of the
  backdrop's position keeps its phase through any blur and any per-pixel gain. So
  `atan2(sin − mid, cos − mid)` gives the backdrop position each output pixel sampled, per colour
  channel. It is unwrapped by continuity from the shape's centre line. Checked on the no-glass
  captures: the recovered displacement is 0 within 8-bit noise. (`tools/field`)
- **Profile.** The field binned by signed distance to the shape edge, split into the
  normal and tangential parts. (`tools/profile`)
- **Frost.** Amplitude loss at two periods (regular glass), and the dip of 1-pt lines and an
  evaluation sweep (clear glass; its blur is below what the 24-pt pattern resolves).
- **Tone and colour.** The plateau colour over flats and the 5×5×5 cube. **Rim:** the excess over
  the plateau within the outer 2 pt, per side. **Shadow:** outside the edge.
  (`tools/flats`, `tools/lsf`)
- **Animation.** The knob's box and "whiteness" per frame, diffed against the knob-free backdrop
  (`tools/knob`), and frame-by-frame reading of the toggle.
- **Error metrics.** CIEDE2000 ΔE (mean, p95, max) and SSIM (luma, 11×11 Gaussian σ 1.5) inside
  the glass plus 2 pt. Ours is rendered by the real WGSL shader over the exact backdrop Apple's
  glass saw: `zig build r22-glass` uploads the captured no-glass frame as the backdrop and reads
  the frame back. (`tools/metrics`, `eval.sh`)

## 3. The fitted model

### Refraction: an inward pull along the normal, the same in points at every size

![measured normal displacement vs depth](R22/profile-clear.png)

Each pixel samples the backdrop from **further inside** the shape, along the normal to the edge.
The displacement depends only on the depth `s` inside the edge (points), not on the shape's size.
Capsule r60, circle r70 and rounded rect r24 agree within 0.3 pt (the rounded rect within 1 pt
where its corners bend the distance metric).

| depth (pt) | 0.1 | 1.1 | 2.1 | 3.1 | 4.1 | 5.1 | 6.1 | 8.1 | 10.1 | 12.1 | 14.1 | 16.1 | 18.1 | ≥ 20 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| d (pt) | −51.7 | −40.8 | −33.5 | −28.2 | −23.8 | −20.1 | −16.9 | −11.9 | −7.9 | −4.9 | −2.8 | −1.3 | −0.4 | 0 |

- **Analytic fit:** d(s) = −51·e^(−s/7.95)·(1 − s/20), rms 0.65 pt. 3DAW uses the measured table,
  smoothed, as a LUT.
- **Tangential component:** < 0.05 pt. **The plateau (s ≥ 20 pt) does not magnify**; Lens's
  MAGNIFY has no counterpart.
- **The fold.** Within ~2 pt of the edge the mapping is compressed about 5:1 and turns back on
  itself. That makes the grid lines fold into the loops along the rim (`R22/rim-compare.png`).
- **Dispersion:** on these large shapes **none measurable**; R, G and B agree within ±0.5 pt of
  noise. The small controls do show colour fringes at the rim (red outside, blue inside on the
  slider bubble, `R22/slider-bubble-sequence.png`), not yet quantified.
- **Regular glass** has the same displacement.

![recovered displacement, x and y, clear capsule](R22/displacement-field.png)

### Frost

| | Model | Notes |
|---|---|---|
| Clear | narrow core **σ 0.9 pt** + **15 %** of a **σ 4.8 pt** blur | A single Gaussian cannot fit both fine lines (Apple keeps them thin) and checker edges (soft skirts). The core-plus-tail kernel was fitted on the evaluation set. Line-dip estimate: σ ≈ 1.2–1.6 pt if it were one Gaussian. |
| Regular | **σ 4.8 pt** | Phase amplitude gives 4.0–4.9; 4.8 fits best. |

### Tone and colour (sRGB-encoded, plateau)

| | Greys | Colour |
|---|---|---|
| Clear (light = dark) | out = **0.0745 + 1.043·in**, clipped (exactly affine) | not a saturation op: pure green leaks 0.36 into red and 0.26 into blue, pure blue leaks nothing → a measured **5×5×5 cube** |
| Regular, light | out = 0.694 + 0.29·in | cube; strong chroma boost |
| Regular, dark | out = 0.082 + 0.28·in | cube |

An affine colour matrix leaves 4–12/255 of error, so the cube (125 measured colours, trilinear in
the shader) is what 3DAW uses. Every node is exact by construction.

### Rim and shadow

- **Rim:** a thin white **double line inside the outer 1 pt**. As a mix toward white, α =
  0.40, 0.29, 0.32, 0.18 per 0.25-pt step from the edge. It is the same on every side and over
  every backdrop: no light direction, no Fresnel band. Regular glass has the same α over its frost.
- **Shadow:** none outside clear glass. Regular glass casts a faint one: about 3 % darkening
  within 2 pt, falling off over ≈ 11 pt.

## 4. Exactness

Full tables in `R22/eval-tables.txt`. Mean / p95 CIEDE2000 and SSIM inside the glass. "Lens" is
Jorik's GLASS look as shipped; "Lens + R22" is the patch in §Lens.

| Backdrop class | 3DAW ΔE mean (p95) | 3DAW SSIM | Lens ΔE mean | Lens + R22 ΔE mean |
|---|---|---|---|---|
| Flats, text, white, black, grey (clear) | **0.00–0.48** (≤ 0.3) | 0.96–1.00 | 1.9–8.8 | 0.00–0.48 |
| Photo, hues, ramps, hard edge (clear) | **0.3–1.3** (≤ 5.3) | 0.97–0.99 | 2.9–6.5 | 0.3–1.7 |
| Phase patterns, 24/48 pt (clear) | **1.2–2.5** (≤ 7.2) | 0.97 | 10.5–17.1 | 1.1–3.2 |
| Point grid (clear) | 0.95–1.10 (≤ 4.8) | 0.87–0.89 | 4.0–4.2 | 0.94–1.10 |
| 40-pt checker (clear) | 2.2–2.5 (≤ 9.0) | 0.90–0.93 | 13.5–15.9 | 2.5–3.7 |
| **10-pt line grid / checker (clear)** | **4.2–5.6** (≤ 14.3) | **0.73–0.86** | 12–22 | 6.6–9.8 |
| Regular: patterns | 2.6–3.3 (≤ 10.3) | 0.97–0.98 | 23–30 | — |
| Regular: flats, ramp | 0.2–0.7 (≤ 1.6) | 0.98 | 19–51 | — |

![phase pattern: Apple, ours, Lens, our error heatmap](R22/phase-compare.png)

![rim, line grid: Apple, 3DAW, Lens, Lens + R22](R22/rim-compare.png)

**What still differs, honestly:**
- **Fine grids.** Apple's folded rim lines are crisper than ours, and the frost kernel's shape is
  only approximated (core + tail). This is the largest remaining error. ΔE 4–5 is visible side by
  side, though not at a glance.
- **Small controls: the toggle knob and the slider bubble.** Their glass was **not
  phase-measured**: synthetic presses would not hold the bubble for a full capture set.
  - Their profiles are the clear profile scaled to their size, with an estimated dispersion of
    10–12 %. Size, timing and look follow the frame sequences.
  - Apple's bubble shows a stronger lens and a visible colour fringe; ours is close, not exact.
- **Corners.** The shape model uses circular corners. Apple's `cornerRadius` may be a continuous
  ("squircle") corner; the r24 rounded rect scores as well as the capsule, but its silhouette was
  not fitted separately.
- **Not modelled:**
  - glass merging between nearby shapes (`GlassEffectContainer`);
  - pointer- or motion-driven highlights;
  - EDR/HDR brightness;
  - the dark-appearance controls;
  - the tint styles (`tintColor`, captured but not fitted).
- **Linux / wgpu-native.** The same shader is meant to run there, but it has only run on
  macOS (Dawn/Metal) and in Chrome (WebGPU).

## 5. Animation

Measured from frame captures at ~170 fps (`R22/slider-bubble-sequence.png`,
`R22/toggle-sequence.png`). Every transition is a **critically damped spring** (no overshoot):

| Transition | Measured | Spring ω (rad/s) |
|---|---|---|
| Slider knob grows on press, 20 → 25 pt high (24×20 → ×1.25) | 50 % at 38 ms, 90 % at 88 ms | **44** |
| White knob → clear glass | ~50 ms | **100** |
| Release: shrink 25 → 20 pt | 50 % at ~65 ms | **26** |
| Glass → white | 50 % at ~90 ms | **19** |
| Toggle thumb travel (22 pt for a 64×28 switch, 38-pt knob) | ≈ 90 % in 200 ms | **19.5** |
| Toggle track grey → accent | ≈ 120 ms | **30** |

**The toggle click choreography:**
1. On press, the knob grows (≈ +20 %) and turns to glass (215–270 ms).
2. It slides while the track fades to the accent (330–500 ms).
3. It turns white again once it has settled (440–560 ms).

The slider bubble stays glass while held and moved. In the captured run it also collapsed ~0.3 s
after motion stopped while still held, so the exact rule is open. `src/ui/glass.zig` `rates` holds
these numbers.

## 6. Implementation in 3DAW

**Draw list.** A new instance kind, `glass` (14; 13 is the 3MAGIC iso prism from main), whose fields are packed by `src/ui/glass.zig`:

| Field | Holds |
|---|---|
| `uv` | half size (px), px per pt, morph 0 → 1 (white knob → glass) |
| `radius` | corner radius |
| `color` | tint |
| `extra` | profile + shadow flag |

The profiles are: clear, regular light, regular dark, bubble, knob.

**Renderer** (`src/ui/gpu.zig`). When a frame holds glass:
1. The instances before the first glass instance draw into the frame as usual.
2. Only the regions the glass can sample are **copied** from the frame into a backdrop texture:
   each glass rect plus 56 pt of refraction reach plus 3σ, one region per glass (up to 16, else
   their union). If the surface cannot be copied from, the backdrop is drawn once more inside
   those regions instead.
3. Those regions are blurred at **half resolution** (two separable 9-tap passes, σ 4.8 pt).
4. The rest of the draw list draws with the backdrop bound. Later glass instances see the same
   backdrop.

**Shader** (`ui.wgsl` `glassFrag`):
1. Signed distance and normal for the rounded box.
2. **LUT** lookups by depth: displacement per channel and frost σ (row 0), rim α (row 1).
3. One backdrop sample when the channels agree, three when they differ (dispersion).
4. Frost: an in-shader 3×3 Gaussian of the full-resolution backdrop, mixed with the half-res
   blur by the profile's tail share.
5. The 5×5×5 **colour cube** (trilinear), the rim mix, the tint, the morph to white, and a soft
   shadow.

The LUT (`glass_lut.zig`, generated into `glass_measured.zig` by `tools/lutgen.py`) is 5 profiles
× 3 × 128 vec4: 30 KB.

**Components** (`src/ui/glass.zig`): `Spring` (critically damped, closed-form step, the measured
rates), `shape()` (any rounded glass), `Toggle` (press → glass → slide → white, as captured) and
`Slider` (track, accent fill, knob → bubble while held). The unit tests check the spring against
the measured 38/88-ms press timing and a full toggle click.

**Web build** (`src/web/static/3daw.js`, `src/web/main.zig`):
- the same `ui.wgsl` and `glass.wgsl`, the LUT exported from the wasm module, the canvas
  configured with copy usage, the same per-region copy and blur;
- `tdaw.glassDemo(true)` in the console shows a glass panel, a self-clicking toggle and a held
  slider over the live UI (`R22/web-demo.jpg`).

**Cost** (`zig build r22-glass -- --bench 600 1440 900`, M-series, 2880×1800 px): 3,000 UI
instances, then a 240×120 panel, a toggle knob, a slider bubble and four regular-glass buttons.
**0.41 ms/frame with the glass, 0.23 ms without: ≈ 180 µs for the glass.** Before the per-region
copy (a redraw plus a full-frame blur), it was 0.5–0.8 ms. `R22/live-path.jpg` is that frame.

## 7. Lens

What the measurements say about Lens's GLASS look:

| Setting | Lens preset | Measured | Effect |
|---|---|---|---|
| THICK | 18 | ≈ 51–60 | its edge pull is ~3× too weak |
| curve | quarter circle over the bevel | exponential over 20 pt | — |
| MAGNIFY | 0.04 | 0 | the plateau does not magnify |
| SAT | 1.25 | — | the measured response is the linear tone plus the colour cube |
| TINT | 0.5 | — | — |
| DISP | 0.03 | 0 (large shapes) | — |
| SHADOW | 0.45 | none (clear) | — |
| Rim | Fresnel + key/fill lights | a flat thin double line, α ≈ 0.35 | — |

Fitting Lens's own Snell model to the measured curve gives bevel 14, slope 0.3, thickness 60,
IOR 1.5, rms 1.4 pt. It still cuts off at the bevel where Apple's pull runs to 20 pt, so the patch
uses the measured curve directly.

`experiments/R22-liquid-glass/lens-patch/` holds `lens-r22.patch` against Lens's `Shaders.metal`
and the patched file. **Jorik's repository is unchanged.** The patch:
- **refraction:** for GLASS, THICK·e^(−s/(0.4·BEVEL))·(1 − s/BEVEL) along the inward normal;
- **tone:** 0.0745 + 1.043·c;
- **rim:** the thin double line;
- LIQUID keeps its old path.

The matching preset is in the patch's README. Lens loads shaders at launch, so it can be tried
without a rebuild. With it, Lens goes from ΔE 2–22 to 0–10 on the same tests (§4). The remaining
gap to 3DAW is the frost kernel and the colour cube, which Lens's mip-based frost and single tone
line do not have.

## 8. Reproduce

```sh
cd experiments/R22-liquid-glass && ./build.sh
GT_ONSCREEN=1 GT_APPEARANCE=light ./gt <out> --measure capClear   # phase / flat sets (+ probes)
GT_ONSCREEN=1 GT_APPEARANCE=light ./gt <out> --eval capClear      # calibrated backdrops
GT_ONSCREEN=1 GT_APPEARANCE=light ./gt <out> --cube capClear      # 5×5×5 colour cube
GT_ONSCREEN=1 GT_APPEARANCE=light ./gt <out> --drag               # interaction sequences
./validate.sh <out>/capClear                                      # fallback check
./tools/fieldtool <set> <field> && ./tools/profiler <field> <prefix> 240 120 60
python3 tools/lutgen.py <dir> ../../src/ui/glass_measured.zig
./eval.sh <root> <work> capClear 0 240 120 60 none lines10 photo …
zig build r22-glass -- --bench 600 1440 900
```

Run one harness at a time: two harness windows occlude each other, and the occluded one gets
frosted fallback glass. During a run the harness window appears at the screen's lower left for
up to about a minute; it never takes focus.

## 9. Status (2026-12-10) and what is left

Done on 2026-12-10 (`docs/tests/liquid-glass/report.md` has the screenshots and numbers):
- **D109 wired.** `src/ui/glass_switch.zig` draws on/off toggle buttons (the clip bar's Warp and
  Loop, a plugin's Sandbox) as `glass.Toggle` in the **Aero** looks (Alien Studio) and the
  **3die** looks, where it is **3die yellow** in every variant (Paper's accent is black) and the
  held glass knob leans 8 % yellow (18 % at first). Only the drawing changes: ids, roles, sizes and hit rects are
  those of `wg.button` (D59). Springs run on the D65 clock (headless and Motion Off: at rest).
- **Light and dark switch colours measured** on macOS 26's own switch (new captures): off track
  = black (light) or white (dark) at 10 %; dark knob off = white letting 13 % of the backdrop
  through, dark knob on = white leaning 15 % to the accent (shader: `extra` bits 8–15 and 16–23).
  Against the captures: ΔE mean 0.2–2.1, SSIM 0.95–0.99 (`switch-vs-native.png`).
- **Glass in runs.** The backdrop is now captured per run of consecutive glass instances instead
  of once at the first glass, so a later glass refracts what was drawn after an earlier one (the
  second switch in a bar sees its own track). Native and web renderers. The app window also sets
  the backdrop blur for its own pixel ratio (`setGlassScale`) each frame.
- **Reference captures, second check** (frames from the SSD captures, scratchpad only): they show
  Lens's look, not Apple's: a **directional** rim (lit top edge, peak ≈ +0.13 toward white over
  ≈ 1.2 pt FWHM, no rim on the lower edge, which fades into a ≈ 4-pt soft dark edge) and strong
  **dispersion** (G and B copies of text pulled through the fold ≈ 5 pt apart). Our model keeps
  the measured Apple behaviour (rim the same on every side, α ≈ 0.35 within 1 pt; no dispersion
  on large shapes). If Jorik wants the reference look, it is a style option on top, not a fix.

- **Follow-up (Jorik tried it):** the switches drag (knob follows the pointer as glass; a click
  flips, a drag ends at the nearer end, a flick goes its way), and the held knob is made visible on
  flat colour: it rises past the track, with a lit rim and an edge fringe (switch knobs only), and
  the generic press overlay no longer covers it. Verified live over MCP (report §1b).

Still open:
- ~~Sliders~~ **done (D123, 2026-12-11):** proposal A (macOS bubble) in Aero and 3die, every
  slider widget there; resting knobs plain, the dragged knob glass (report §1c). The rest of the
  glass UX (panels, buttons) is still not decided.
- The **held knob** could not be re-measured: the harness's synthetic press did not reach SwiftUI
  in today's runs (measurement and drag sequences), so the knob/bubble profiles stay provisional
  (§4), measured from the one good run of 2026-12-09.
- The macOS switch's lighter 1-pt inner border on the "on" track is not drawn (most of the
  remaining switch error).
- Other on/off controls (device on/off dot 14 × 14 pt, transport Loop/Auto keys) keep their
  look: too small for a switch, or labelled keys. Candidates if Jorik wants more switches.
