# Console renders vs the R14 board

Renders: `ui_screenshot` of the running app (`3daw --theme console`, 1440×900 pt at 2x), driven by
`scripts/theme_shots.py --audio --workspace arrange_session` (the Arrange + Session preset) (master muted, so analyzers, meters and gain reduction show
live data). Reference: `design/concepts/renders/R14-look-console.png` on `claude/r14-identity-a985cd`.

| file | view |
|---|---|
| `workspace.png` | top console, arrangement (5 tracks + one track per tool), rack of Vox (EQ, Compressor, Reverb) |
| `eq.png` `compressor.png` `limiter.png` `multiband.png` `saturator.png` `delay.png` `reverb.png` `tune.png` `shaper.png` | each tool alone on its track, device area dragged tall and the device widened (D67 full editor area) |
| `../studio/studio-*-shaper.png` | the same session switched to Studio Dark / Light (`ui_theme_set`) |

## Matches

- **Frames:** chamfered modules with a neon outer rim, an inner rim, screws and a notch tab
  ("01 EQ", "02 COMPRESSOR"); the top console framed in cyan with a "3DAW · CONSOLE" tab.
- **Per-tool neon:** EQ cyan, compressor orange, limiter red, multiband yellow, saturator
  orange-red, delay mint, reverb violet, Tune magenta, shaper lime, on dark navy plates.
- **7-segment readouts** with ghost 8s and glow: position, tempo, GR, drive, feedback, cents,
  Space decay time.
- **LED cells:** EQ spectrum 96×30 with red clip cells and peak dots; compressor transfer and GR
  history hanging from the top; multiband per-band history; shaper cells under the curve; LED
  meters and parameter bars; Tune cents strip.
- **Dials** (reverb): lit tick rings, glowing value arcs, pointer lines.
- **Dotted glowing curves:** EQ sum, transfer curves, reverb decay EQ, shaper.
- **Arrangement:** track plates with colour spines and caps names, clips with neon outlines,
  name tabs and dot-column waveforms.

## Differences (and why)

- **Layout is today's, not the board's.** Themes cannot move or resize anything (D59 rule,
  enforced by `theme_test.zig`). The board's browser column, rack summaries with dials, and
  dial rows under the editors are layout; they belong to the workspace presets / editor area
  work (D60, D67). So compressor/limiter/multiband/saturator/delay/Tune keep their parameter
  rows (now LED bars) instead of rows of big dials; the Console instrument display sits in the
  width the rows leave.
- **Type:** Inter only (no DIN-style condensed face bundled; R14 §4.4 lists OFL candidates).
  Upper-case only where text does not size a layout box.
- **Waveforms** keep the D28/D49 rainbow colouring by default (dots coloured by spectrum) where
  the board used clip-colour dots; set the timeline to clip colour (V) for the board's look.
- **EQ handles** are numbered diamonds without the board's ring around the focused one; the
  dashed focus ring exists for dials (keyboard focus).
- **Tune pitch grid** shows the live detected/corrected history (from the FX meter path) rather
  than edited notes; the synthetic test vocal glides, so the target cells jump.
- **Reverb** keeps Pro-R's blue/yellow handle semantics (D61) on the Console well.
- **No detached floating Tune window** (D68 floating areas are another thread).
