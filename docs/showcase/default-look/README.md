# Default look: legibility audit and three palette directions (D169)

**Answer with a number: "palette 1", "palette 2" or "palette 3"** (or "palette 2, but …").

Every screen below is the real app, rendered offscreen by `scripts/default_look_gallery.py` from the same song. Each palette is a patch over the current default look, Classic (D122), applied live with `ui_theme_patch`. Only colours change: layout, sizes and fonts stay the same, and the other looks are untouched. The patches are in [`palettes/`](palettes/). Contrast numbers come from `scripts/default_look_contrast.py`, and the raw numbers are in [`contrast.json`](contrast.json).

| # | palette | idea |
|---|---|---|
| 0 | Current (Classic) | Live's medium-grey ladder with a cool tint and orange `#f2a33a`. A lit key has 9 pt dark text on saturated orange. |
| **1** | **Mono** | Brutal minimal. Neutral greys with no tint and wide, even steps. Near-white text. No hue in the chrome at all: the accent is paper-white, so a lit key is white with black text (ink on paper). Colour appears only where it carries meaning: clips, meters, play, record and automation. |
| **2** | **Signal** | Charismatic. It keeps Live's medium-grey ladder (neutral, re-spaced for contrast) and adds one soft electric-violet accent. A lit key is light violet with near-black text: a pastel, so it is not dark text on a saturated fill. |
| **3** | **Ember** | Deep and warm. Near-black warm charcoal, warm-white text, and 3DAW's orange deepened to ember. A lit key is ember with white text. Surface steps are kept low so that lit keys stand out by brightness, not by hue alone. |

## The screens

| screen | 0 current | 1 Mono | 2 Signal | 3 Ember |
|---|---|---|---|---|
| Arrangement (clips, automation) | ![](0-current/1-arrangement.png) | ![](1-mono/1-arrangement.png) | ![](2-signal/1-arrangement.png) | ![](3-ember/1-arrangement.png) |
| Mixer | ![](0-current/2-mixer.png) | ![](1-mono/2-mixer.png) | ![](2-signal/2-mixer.png) | ![](3-ember/2-mixer.png) |
| Device (EQ, Compressor, Saturator, Reverb), 2× | ![](0-current/3-device.png) | ![](1-mono/3-device.png) | ![](2-signal/3-device.png) | ![](3-ember/3-device.png) |
| Report an issue, 2× | ![](0-current/4b-report-zoom.png) | ![](1-mono/4b-report-zoom.png) | ![](2-signal/4b-report-zoom.png) | ![](3-ember/4b-report-zoom.png) |
| Render dialog, 2× | ![](0-current/5b-render-zoom.png) | ![](1-mono/5b-render-zoom.png) | ![](2-signal/5b-render-zoom.png) | ![](3-ember/5b-render-zoom.png) |
| Context menu (list, Colour open), 2× | ![](0-current/6b-menu-zoom.png) | ![](1-mono/6b-menu-zoom.png) | ![](2-signal/6b-menu-zoom.png) | ![](3-ember/6b-menu-zoom.png) |
| Radial menu (Colour open, D170 layout), 2× | ![](0-current/7b-radial-zoom.png) | ![](1-mono/7b-radial-zoom.png) | ![](2-signal/7b-radial-zoom.png) | ![](3-ember/7b-radial-zoom.png) |

Whole-window shots of the report form, the Render dialog and both menus: `<n>-<palette>/4-report.png`, `5-render.png`, `6-menu-list.png` and `7-menu-radial.png`.

## Contrast per palette

Each cell shows the worst pair in its group (WCAG 2.x ratio; ΔL* is CIELAB lightness). ✗ marks a group with a failure.

| # | palette | body text | secondary | hint / placeholder | unlit key | lit key | unlit ≠ disabled (ΔL*) | lit ≠ unlit | accent | play / record | focus | clip names | fails |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 0 | Current (Classic) | 5.5:1 | 3.8:1 ✗ | 3.1:1 ✗ | 4.6:1 | 9.3:1 ✗ (dark on saturated) | 26 ✗ | 3.7:1 | 4.5:1 | 2.8:1 ✗ | 11.9:1 | 3.5:1 ✗ | 8 |
| 1 | Mono | 12.5:1 | 7.8:1 | 5.0:1 | 10.2:1 | 17.6:1 | 37 | 10.2:1 | 12.5:1 | 4.2:1 | 16.5:1 | 5.3:1 | 0 |
| 2 | Signal | 10.6:1 | 7.0:1 | 4.8:1 | 8.3:1 | 8.1:1 | 34 | 3.8:1 | 4.9:1 | 3.6:1 | 9.2:1 | 5.4:1 | 0 |
| 3 | Ember | 14.5:1 | 9.7:1 | 5.3:1 | 12.7:1 | 4.5:1 | 37 | 3.2:1 | 3.6:1 | 4.9:1 | 10.1:1 | 5.2:1 | 0 |

**Targets.**
- Body text, secondary text, hints, both key states and clip names: AA, 4.5:1.
- Accent, state and focus indicators: UI, 3:1.
- Lit vs unlit fill, in brightness alone (so colour-blind users see the state): 3:1.
- Unlit vs disabled text: ΔL* ≥ 30, so an enabled key never looks disabled.
- No lit key may be dark text on a saturated fill (saturation > 0.55).

## Legibility audit of the current default look (worst first)

1. **Report an issue** ([crop](0-current/4b-report-zoom.png)). This is the screen that triggered D169.
   - Lit keys ("Just this panel", "[x] screenshot", "Send") are 9 pt near-black text on saturated orange. The ratio is 9.3:1, but the text is small and the saturated fill makes it vibrate.
   - The unlit "Whole window" key uses the same grey fill as Cancel. Its text sits only ΔL* 26 above the dim (disabled) text, so it reads as disabled.
   - The screenshot switch is the words "[x] screenshot", not a switch.
   - The orange caret and orange underline use the same colour as the lit keys.
   - The placeholder hint is `text.dim` at 3.1:1, and its "⌘↩" shows only ⌘: ↩ is not in the font atlas.
2. **Every `View.button` key is labelled in the 9 pt micro face.** This affects the Render dialog, the device keys and the report form. A theme cannot change it, because themes may not change fonts (layout lock).
3. **Secondary text fails AA on raised surfaces.** `text.secondary` measures 3.8:1 on `surface.raised` and 4.4:1 on `area.header` and `device.body`. This covers device parameter names (Threshold, Ratio …), header labels and Render dialog row names.
4. **One accent carries too many meanings.** Orange marks lit keys, Auto keys, track-number activators, the selection, the playhead, the caret, the dialog top rule, value fills and the loop brace, so it no longer tells you which thing is "on".
5. **Record red on raised keys is 2.8:1**, below the 3:1 needed for a state.
6. **Clip names on dark clip colours** reach 3.5:1 on the slate clip colour `#5c6570`.
7. **Hard-coded colours ignore the look.**
   - The Reverb "Modern / Vintage / Plate" key is always blue.
   - The EQ curve is always yellow.
   - The `chat` badge is always red with white text.

   They stay the same in every palette (visible in the device row above).
8. **Glyphs missing from the font atlas draw nothing.** Sort arrows, clip-box fold ▸▾, the take rating ★, the automation shapes ▤ ⌐, ⌫, ⏎ / ↩ and the text caret │ are all blank (see [the icon inventory](../icons/inventory.md)).

## What phase 2 changes beyond tokens (after the pick)

The chosen palette becomes the default look's tokens: `design/themes/classic.json`, plus a new `ink.dark` token. Other looks are unaffected. The audit also needs these code fixes:

| fix | file | owner |
|---|---|---|
| Key labels at 10–11 pt; the lit key uses `text.on.accent`; unlit keys get a 1 pt rim so they never look disabled | `src/ui/view.zig` `View.button` | shared widget code (the Arrangement thread is reworking widgets for D167): to coordinate |
| "[x] screenshot" becomes a switch (icon I38 A or C); "⌘↩" drawn as glyphs | `src/ui/devtools/report.zig` | no other thread |
| Render dialog keys and row labels follow the same rules | `src/ui/render_ui.zig` | Arrangement thread (D168) |
| Reverb mode key and EQ curve use tokens | `src/ui/reverb_ui.zig`, `src/ui/eq_ui.zig` | no other thread |
| Glyphs drawn as icons instead of missing text | many (see the icon inventory) | D171 redraw |

Already in this branch (no visible change to the default):
- The `ink.dark` token (`src/ui/tokens.zig`, used by `View.inkOn` in `src/ui/view.zig`). It lets a look give lit keys light text while clip names on light clip colours keep dark ink. It is unset in every shipped look, so nothing changes until a palette sets it.

## Regenerate

```bash
zig build -Doptimize=ReleaseFast && python3 -I scripts/default_look_gallery.py
```

```bash
python3 -I scripts/default_look_contrast.py
```
