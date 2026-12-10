# Liquid Glass switch (D109) and slider proposals — test report

2026-12-10 · suite: 99/99 steps, 850/865 tests passed (15 skipped; after §1b) · branches `claude/liquid-glass-2-e342a3` (merged), `claude/glass-drag` (§1b) · research: `docs/research/R22-liquid-glass.md` §9

**For Jorik:** the switch is wired. **Pick a slider** (§4): A, B, C, or none.

## 1. What is wired (D109)

- In the **Aero** looks (Alien Studio, Abyss, Daylight) and the **3die** looks, on/off toggle buttons
  are drawn as the R22 Liquid Glass switch. That covers the clip bar's **Warp** and **Loop** and a
  plugin's **Sandbox**. Code: `src/ui/glass_switch.zig`, `glass.Toggle` in `src/ui/glass.zig`.
- **3die is yellow** in every 3die variant: 3die's own `#f2ee3a`. Paper's accent is black and Mono's
  grey, so the switch does not use the theme accent there. While held, the glass knob leans 8 %
  yellow (18 % before §1b). Aero uses its theme accent and clear glass.
- **Only the drawing changes.** The box keeps the id, role, name, `checked` state, size and hit rect
  of `wg.button`, so MCP, layout and behaviour are the same in every look (D59).
- **Motion:** the model flips on press. While held, the knob turns to glass, grows 20 % and slides;
  on release it turns white again. These are the R22 measured springs on the D65 clock. Headless
  renders and Motion Off draw the switch at rest.
- **Light/dark:** chosen by the look's panel colour. 3die Paper is light. The other looks are dark;
  Alien Studio Daylight's panels are dark glass over the bright sky.

### In the app

`bench-ui --theme <look> --clip-bar off|on [--hold-warp]` (new flags) selects the first clip. Each
crop below is the real app frame (2× px). The rows are 3die, 3die Paper, Alien Studio and Alien
Studio Daylight, each shown with Warp off, on, and on while held. The second switch on each row is
Loop (off).

![the clip bar in four looks: Warp off / on / held](app-clip-bar.png)

### The switch in each look

`zig build r22-glass -- --switches <dir>` draws the switch with each look's own tokens through the
app's code (`glass_switch.style`, `Toggle.instances`, `drawSwitch`):
- top row: macOS size 64 × 28 pt over an accent band, so the held knob has something to refract;
- middle row: the clip bar at 40 × 16 pt, as in the app;
- bottom row: the same switch at 2×.

| | |
|---|---|
| ![3die](switch_3die.png) | ![3die Paper](switch_3die-paper.png) |
| ![Alien Studio](switch_alien-studio.png) | ![Alien Studio Daylight](switch_alien-studio-daylight.png) |

At 40 × 16 pt the label (WARP, LOOP) does not fit beside the knob. It is left out, and the dwell
tooltip names the switch (D96). At larger sizes the label sits on the free side of the track.

## 1b. Follow-up after Jorik tried it (2026-12-10): drag, and glass you can see

Jorik's feedback on main's build was that the switches were only binary (click, no drag) and that
the glass wasn't visible at all.

**Why the glass didn't show.** It *was* rendering. Reproduced in a windowed ReleaseFast build with
the 3die look and Warp held: the held knob is a clear lens over a flat yellow track and a flat dark
panel. Clear glass over flat colour has nothing to bend, and the measured rim (α 0.35 within 1 pt)
disappears on a 16-pt switch. On top of that, the generic press overlay was drawn *over* the knob.
So the held knob read as a flat yellow blob:

![main's build, 3die: at rest and held](switch-live-before.png)

**Fixes:**
- **The knob rises past the track while held or dragged.** It grows 60 % taller, against macOS's
  20 % inside a 28-pt track. The track's edges now run through the lens and bend.
- **A lit rim and an edge fringe on the switch knob.** The upper edge is bright, the lower edge
  shaded, and there is a colour fringe where edges are pulled through. This is the style of the
  reference captures (R22 §9). It is per instance (`kind` bits 8–15 and 16–23) and used only by the
  switches; the measured model is unchanged for every other glass.
- **The press overlay** no longer draws over glass switches, which have their own pressed look.
- **3die's yellow tint on the held glass** is down from 18 % to 8 %. Over the yellow track it only
  flattened the lens.

**Drag (glass looks only; other looks keep act-on-press).**
- A press commits nothing.
- The knob follows the pointer as glass, and the track colour follows the side it is on.
- Release decides: a click with no movement (≤ 3 pt) flips; a drag ends at the nearer end; a flick
  of ≥ 250 pt/s goes the way it was thrown.
- Code: `glass_switch.Drag`, `View.drag = .gswitch`, `devices.switchValue` / `setSwitch`.
- Unit tests cover click, short drag, flick and the held knob size. A View test drives the real
  input path in 3die.

**Verified in the real app** (windowed ReleaseFast, own instance, `--no-plugin-scan`), driven over
MCP. `ui_drag` with `hold: true` took the screenshots while the button was still down.

| look | press and hold | click | drag halfway (held) | drag to the end |
|---|---|---|---|---|
| 3die / 3die Paper / Alien Studio | value unchanged | flips on | value unchanged, knob mid-travel as glass | flips off |

Columns in the image: at rest, held, dragged halfway and held. Rows: 3die, 3die Paper, Alien Studio.

![live app over MCP: rest, held, half drag](switch-live-held-drag.png)

**At rest** the knob stays solid (white, or grey in dark), as on macOS. If Jorik wants glass
visible even at rest, the knob could keep part of its glass (say 40 %): one constant in
`glass_switch.style`.

## 2. Against macOS 26's own switch

The SwiftUI `Toggle` (`.switch`, `.large`) was captured fresh with the R22 harness in light and
dark appearance, over white and black. Our switch was rendered at the same place by the real WGSL
shader (`zig build r22-glass -- --toggle`). Metrics are CIEDE2000 ΔE and SSIM inside the switch
(64 × 28 pt, r 14) plus 2 pt (`tools/metricstool`). The geometry matches exactly: track 64 × 28 pt,
knob 38 × 24 pt.

Measured on the captures and now built in (shader `extra` bits 8–15 and 16–23):
- **Off track:** black at 10 % in light appearance (229 over white), white at 10 % in dark.
- **Dark knob, off:** white letting 13 % of the backdrop through (221 over black, 255 over white).
- **Dark knob, on:** white leaning 15 % to the accent, (225, 235, 254) at the system blue.
- **Light knob:** white, with the shadow.

| appearance | backdrop | state | ΔE mean | ΔE p95 | ΔE max | SSIM |
|---|---|---|---|---|---|---|
| light | white | off | 0.81 | 4.25 | 7.1 | 0.969 |
| light | white | on | 1.88 | 5.87 | 21.0 | 0.987 |
| light | black | off | 0.24 | 0.00 | 35.0 | 0.991 |
| light | black | on | 1.72 | 5.87 | 21.0 | 0.985 |
| dark | white | off | 0.76 | 3.95 | 6.3 | 0.946 |
| dark | white | on | 2.13 | 5.99 | 15.9 | 0.991 |
| dark | black | off | 0.51 | 0.67 | 26.2 | 0.993 |
| dark | black | on | 1.99 | 6.20 | 18.1 | 0.989 |

Before the dark colours were measured, the dark rows scored ΔE 3.6–4.4 and SSIM 0.93.

![macOS (left), 3DAW (middle), ΔE heatmap (right): light off/on, dark off/on over black, dark on over white](switch-vs-native.png)

**What still differs:** the macOS "on" track has a lighter 1-pt inner border that we do not draw,
and our knob edge is a little darker. That is the ring in the heatmaps and most of the p95.

**Not re-measured: the held (glass) knob.** Today the harness's synthetic press did not reach
SwiftUI, either in the held-measurement runs or in the drag sequences (R22 §1 warns of this). The
knob and bubble glass therefore still rest on the one good run of 2026-12-09 and stay provisional.

## 3. Reference captures: second check of rim and dispersion

Frames were taken from the SSD captures into the scratchpad only. Nothing from them is in the repo.
They show the GLASS look of Jorik's own drawing tool, not Apple's glass, so they check *style*
rather than *exactness*:

| | Reference frames | 3DAW (measured on Apple, R22 §3) |
|---|---|---|
| Rim | **Directional:** lit top edge, peak ≈ +0.13 toward white, ≈ 1.2 pt FWHM, gone by 2 pt. The lower edge has no rim and fades over ≈ 4 pt. | The same on every side: a thin double line, α ≈ 0.35, inside the outer 1 pt. |
| Dispersion | **Strong:** green and blue copies of text pulled through the fold sit ≈ 5 pt apart (h264 4:2:0, so ±0.5 pt). | None on large shapes (±0.5 pt). Small controls fringe at the rim (red outside, blue inside). |
| Fold | Text mirrored inside the rim. | The same fold, ~5:1 compression within 2 pt. |

The fold agrees. The rim and the dispersion are a deliberate style in the references, well beyond
what Apple's glass does. If Jorik wants that look in 3DAW, it would be a style option (a light
direction and a dispersion amount), not a correction of the measured model.

## 4. Slider proposals: pick one (none is wired)

`zig build r22-glass -- --slider <dir>` draws them with each look's tokens. Each proposal is shown at
rest (left) and held (right), over a dB scale.

- **A · macOS bubble.** A 4-pt track. A white 24 × 20 pt knob turns into a ×1.25 glass bubble
  while held. It is Apple's own (R22 measured it), compact, and familiar. The glass shows only
  while dragging.
- **B · glass fader.** The 14-pt track is itself a glass tube over the scale and the fill. A slim
  white cap marks the value and turns into a glass lens while held. Glass is always visible, and the
  tube suits mixer and device faders. It is the most "Liquid Glass" of the three. It costs more GPU:
  one glass per slider all the time.
- **C · readout bubble.** A small solid knob. While held, a glass bubble rises above it and carries
  the value (−6.2 dB). The finger never hides the value, which helps precise edits; at rest it is as
  quiet as A.

| | |
|---|---|
| ![3die](slider_3die.png) | ![3die Paper](slider_3die-paper.png) |
| ![Alien Studio](slider_alien-studio.png) | ![Alien Studio Daylight](slider_alien-studio-daylight.png) |

The proposals can be combined: B's tube with C's readout bubble while held.

## 5. Renderer changes found on the way

- **Glass in runs.** The backdrop used to be captured once, at the first glass of the frame, so a
  later glass did not see anything drawn after an earlier one. For example, the Loop knob, held,
  would have shown the bar without its own track. Each run of consecutive glass instances now gets
  its own backdrop copy and blur, in `gpu.zig` and `3daw.js`. That is one extra copy and two
  half-res blur passes per run, scissored to the run's reach.
- The app window now sets the backdrop blur for its own pixel ratio each frame. Before, only the
  r22 tool did.
- `Kind.glass` is now **14**, because main took 13 for the 3MAGIC iso prism.

## 6. How to reproduce

```
cd experiments/R22-liquid-glass && ./build.sh
GT_ONSCREEN=1 GT_APPEARANCE=light ./gt <dir>/native_light __toggleOn        # and __toggleOff, dark
zig build r22-glass -- --toggle <cases>   # lines: <out.rgba> <on> <dark> <bg grey> <accent hex>
tools/metricstool <capture.png> <ours.png> 64 28 14 <heat.png>
zig build r22-glass -- --switches <dir>   # and --slider <dir>
zig build bench-ui -Doptimize=ReleaseFast -- --seconds 1 --tracks 8 --theme 3die --clip-bar on --hold-warp --screenshot shot.png
```
