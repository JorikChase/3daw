# Icons: one language (D171)

**Answer per icon, for example "I03 B, I05 A, I19 C, logo L2".** Any icon you don't mention gets candidate A.

- [`contact-sheet.svg`](contact-sheet.svg) ([png](contact-sheet.png)): every icon 3DAW draws, numbered I01–I60.
  - Each row shows the current drawing, then candidates A, B and C (2–3 per icon) in the proposed language.
  - Each icon appears at 3× and at its real 16 pt size, on the default look's dark surface.
  - The current drawing is redrawn from the code at the file:line given (grey).
  - A red dashed box means the icon is **blank today**: its glyph is missing from the font atlas.
- [`logo.svg`](logo.svg) ([png](logo.png)): three app-logo candidates, **L1 Three signals**, **L2 Cube of lanes** and **L3 Play in orbit**.
  - Each is shown at 128, 32 and 16 pt, on dark and light tiles, with the wordmark.
  - 3DAW ships no app icon today: `scripts/bundle.sh` looks for `design/icon/`, which does not exist.
- [`language.svg`](language.svg) ([png](language.png)): the grid, the keylines and the rules.
- [`inventory.md`](inventory.md): every icon and logo, where it is drawn, grouped by current style, and every meaning that is drawn in more than one way.

Everything here is authored by hand as SVG in `scripts/icon_sheet.py`. No icon pack was used and nothing was downloaded.

## What is wrong today (from the inventory)

- **Six styles at once:**
  - filled primitive solids;
  - 1–1.5 pt line glyphs (the Live control bar only);
  - letters in chips (M S R A T H W, LOOP / TAP / AUTO, x + − < > « »);
  - Unicode glyphs that the atlas lacks, so they are blank (▲▼▸▾★☆▤⌐⌫⏎↩│);
  - glow shapes (skinned looks);
  - bitmap faces.
- **One meaning, several drawings:**
  - five fold/disclosure glyphs (one never points down);
  - four dropdown carets;
  - five on/off dots;
  - "x" vs "×" vs ✕, and "-" vs "−";
  - loop as the word LOOP in Classic and as a glyph in the Live bar;
  - record red in one bar and grey in the other.
- **Corner radius** varies from 0 to 6 with no rule.
- **The triangle primitive only points right**, so "down" carets are stacks of 1 pt rects and some "down" markers render pointing right.

## The proposed language

- **Grid:** 16 × 16 pt with a 1.5 pt margin. Keylines: circle Ø 12.5, square 11.5, portrait 10 × 13, landscape 13 × 10.
- **Stroke:** one weight everywhere, 1.5 pt (1.25 pt at 12 pt), with round caps and joins.
- **Corners and angles:** box corners r 1.5, keys r 2, pills fully round. Lines at 0°, 45° and 90° only; curves are circular arcs.
- **Fill:** outline by default. Solid only for the media glyphs (play, stop, record) and for the **on** state. On is the same glyph filled or sitting on the lit key, never a different drawing.
- **Colour:** one colour, the control's text colour, or the lit key's text colour once D169 is applied. A second hue appears only as a 5 pt status badge.
- **Sizes:** 16 pt in bars and headers, 12 pt inline in rows and menus.
- **Letters** stay where Live users expect them (M, S, A, B and the track number), drawn as keys of the language: 13 × 12 pt, r 2, with a 1.5 pt rim when off.

## Phase 2 (after the picks)

- **Primitives:** the emitter gains a stroked arc/circle and a rotatable filled polygon, so outline circles and down/left carets no longer need stacked rects. This touches `src/ui/draw.zig`, `src/ui/prim.zig` and `ui.wgsl`.
- **One icon module:** every icon is drawn from a single `src/ui/icons.zig`, and the call sites listed in the inventory switch to it. Most of those files belong to no other thread. Shared widgets (`view.zig`), the Render dialog (`render_ui.zig`) and the ? button (transport bar) are coordinated with their threads.
- **Logo:** the chosen logo becomes `design/icon/icon-1024.png`, which `scripts/bundle.sh` already picks up, plus the web favicon.

## Regenerate

```bash
python3 -I scripts/icon_sheet.py
```
