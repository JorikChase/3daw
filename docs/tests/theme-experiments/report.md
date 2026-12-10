# D95 theme experiments — report

**Question (D95):** a couple of new theme experiments (colourful, rounded) next to the existing looks; the best may become a better theme.
**Answer for Jorik to choose:** five new looks ship as selectable themes — **Soft Console**, **Soft Console Light**, **Arcade**, **Warm Paper**, **Nocturne**. All pass the readability checks below (Classic, the current default, does not). The default is unchanged (Classic, D77).

## How to try them

- **Layouts ▸ Looks** (the grid button right of the gear): Soft Console, Soft Console Light, Arcade, Warm Paper, Nocturne sit below the existing looks.
- **⌘K** → type `theme` or the name (`Theme: Nocturne`, …), or `3daw --theme nocturne`, or MCP `ui_theme_set {"id":"nocturne"}`.
- Files: `design/themes/{soft-console,soft-console-light,arcade,warm-paper,nocturne}.json`. Boards they came from: `design/concepts/theme-experiments/` (HTML, `renders/`).

## What each look is

| look | variant | idea | radii (sm/md pt) |
|---|---|---|---|
| **Soft Console** | dark | pastel hardware: warm violet-grey plates, pastel clips/tools/meters, peach accent; calm over long sessions | 6 / 10 |
| **Soft Console Light** | light | the same pastel family on lavender paper with plum ink and a terracotta accent; display wells stay dark so tool colours read | 6 / 10 |
| **Arcade** | dark | saturated and game-like: deep indigo cabinet, candy-bright tools and meters, sunny yellow accent; the loudest | 6 / 9 |
| **Warm Paper** | light | cream paper, ink text, vermilion accent, mid-saturated colours that read on paper; for daylight sessions | 5 / 9 |
| **Nocturne** | dark | blue-green night with jewel tones (emerald, sapphire, amethyst, topaz) at medium lightness; nothing glares | 5 / 8 |

All five keep Classic's drawing (skin `studio`): they change colours, clip/tool/meter palettes and corner radii only, so layout, ids and hit targets are byte-identical to Classic (theme layout lock, `src/ui/theme_test.zig`). Light/dark: Soft Console has both; Warm Paper is light by concept and Nocturne is its natural dark counterpart; Arcade is dark only (a light Arcade loses the point).

New theme key used by all five: **`meter`** — up to four colours (low → clip), so meters follow the look (`docs/theme/README.md`). Before this, every theme drew Classic's green/yellow/red meters.

## Contrast

`python3 -I scripts/theme_contrast.py <ids>` (WCAG 2.x ratios; ΔE76 for semantic colours). Each cell is the **worst case** in its group; ✗ = at least one item under the bar.

- **text** — text.primary / secondary / dim on bg.app, surface.panel, area.header, surface.raised, device.body (AA ≥ 4.5)
- **on-accent** — text.on.accent on accent, control.text on an unlit key (≥ 4.5)
- **meters** — every meter colour on the meter well, surface.inset (≥ 3, WCAG 1.4.11 non-text)
- **tools** — every tool colour on display.well (≥ 3)
- **state** — play / record / accent on surface.raised (≥ 3)
- **clips** — best available ink on each palette clip colour (≥ 4.5)
- **semantic** — ΔE76 between accent, focus ring, modulation, automation, record, warn (≥ 20, D57)


| look | text | on-accent | meters | tools | state | clips | semantic | fails |
|---|---|---|---|---|---|---|---|---|
| Classic (dark) | 2.4:1 ✗ | 4.6:1 | 5.2:1 | – | 2.8:1 ✗ | 5.9:1 | 11.7 ✗ | 11 |
| Console (dark) | 3.6:1 ✗ | 6.1:1 | 5.8:1 | 5.5:1 | 5.1:1 | 5.9:1 | 26.7 | 5 |
| Soft Console (dark) | 4.9:1 | 7.8:1 | 7.9:1 | 8.6:1 | 4.0:1 | 6.1:1 | 33.4 | 0 |
| Soft Console Light (light) | 5.4:1 | 5.3:1 | 3.1:1 | 7.8:1 | 4.3:1 | 4.8:1 | 25.0 | 0 |
| Arcade (dark) | 5.9:1 | 9.9:1 | 5.6:1 | 5.0:1 | 4.0:1 | 5.4:1 | 41.4 | 0 |
| Warm Paper (light) | 5.0:1 | 5.2:1 | 3.7:1 | 4.2:1 | 5.2:1 | 4.7:1 | 30.1 | 0 |
| Nocturne (dark) | 5.5:1 | 9.2:1 | 6.2:1 | 5.2:1 | 4.4:1 | 5.1:1 | 20.6 | 0 |


Classic's misses are its existing `text.dim` / `text.secondary` on raised surfaces, record red on raised surfaces, and two near-identical semantic pairs (the app reports the same two ΔE warnings in `ui_theme_get`). Console misses `text.dim` only. The app's own guard rails (`ui_theme_get` warnings) are empty for all five new looks, and `src/ui/theme.zig` test "D95: theme experiments are readable" keeps every number above the bar.

Not measured by the script: clip **titles** are drawn with `skin.legibleAt` (it picks the readable ink per clip), and piano-roll notes use the pitch colours (`Colour: pitch`), which no theme changes.

## Screenshots

`docs/tests/theme-experiments/shots/<size>/<look>-<scene>.jpg`, one song for all (five audio tracks with clips, a MIDI riff, an EQ → Compressor → Reverb chain on Vox, playing with Main muted so meters move), at **1440×900** and a small **1024×640** window. The browser is hidden so this Mac's installed third-party plug-ins don't appear. Track colours are the song's own (set by the script), so they are the same in every look; a theme's clip palette applies to tracks you add.

Regenerate: `zig-out/bin/3daw --no-plugin-scan --prefs <tmp> --size 1440x900`, then `python3 -I scripts/theme_experiment_shots.py --port <port> --size 1440x900` (port from the app's `MCP server at` line; keep the display awake, the frame loop waits on its vsync).


### 1440x900

**Arrangement + device chain**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Arrangement + device chain](shots/1440x900/classic-arrangement.jpg) | ![Console Arrangement + device chain](shots/1440x900/console-arrangement.jpg) | ![Soft Console Arrangement + device chain](shots/1440x900/soft-console-arrangement.jpg) | ![Soft Console Light Arrangement + device chain](shots/1440x900/soft-console-light-arrangement.jpg) | ![Arcade Arrangement + device chain](shots/1440x900/arcade-arrangement.jpg) | ![Warm Paper Arrangement + device chain](shots/1440x900/warm-paper-arrangement.jpg) | ![Nocturne Arrangement + device chain](shots/1440x900/nocturne-arrangement.jpg) |

**Mixer**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Mixer](shots/1440x900/classic-mixer.jpg) | ![Console Mixer](shots/1440x900/console-mixer.jpg) | ![Soft Console Mixer](shots/1440x900/soft-console-mixer.jpg) | ![Soft Console Light Mixer](shots/1440x900/soft-console-light-mixer.jpg) | ![Arcade Mixer](shots/1440x900/arcade-mixer.jpg) | ![Warm Paper Mixer](shots/1440x900/warm-paper-mixer.jpg) | ![Nocturne Mixer](shots/1440x900/nocturne-mixer.jpg) |

**Device chain (EQ → Compressor → Reverb, enlarged)**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/classic-device_chain.jpg) | ![Console Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/console-device_chain.jpg) | ![Soft Console Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/soft-console-device_chain.jpg) | ![Soft Console Light Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/soft-console-light-device_chain.jpg) | ![Arcade Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/arcade-device_chain.jpg) | ![Warm Paper Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/warm-paper-device_chain.jpg) | ![Nocturne Device chain (EQ → Compressor → Reverb, enlarged)](shots/1440x900/nocturne-device_chain.jpg) |

**Piano roll**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Piano roll](shots/1440x900/classic-piano_roll.jpg) | ![Console Piano roll](shots/1440x900/console-piano_roll.jpg) | ![Soft Console Piano roll](shots/1440x900/soft-console-piano_roll.jpg) | ![Soft Console Light Piano roll](shots/1440x900/soft-console-light-piano_roll.jpg) | ![Arcade Piano roll](shots/1440x900/arcade-piano_roll.jpg) | ![Warm Paper Piano roll](shots/1440x900/warm-paper-piano_roll.jpg) | ![Nocturne Piano roll](shots/1440x900/nocturne-piano_roll.jpg) |

**Render dialog (⇧⌘R)**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Render dialog (⇧⌘R)](shots/1440x900/classic-dialog.jpg) | ![Console Render dialog (⇧⌘R)](shots/1440x900/console-dialog.jpg) | ![Soft Console Render dialog (⇧⌘R)](shots/1440x900/soft-console-dialog.jpg) | ![Soft Console Light Render dialog (⇧⌘R)](shots/1440x900/soft-console-light-dialog.jpg) | ![Arcade Render dialog (⇧⌘R)](shots/1440x900/arcade-dialog.jpg) | ![Warm Paper Render dialog (⇧⌘R)](shots/1440x900/warm-paper-dialog.jpg) | ![Nocturne Render dialog (⇧⌘R)](shots/1440x900/nocturne-dialog.jpg) |

### 1024x640

**Arrangement + device chain**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Arrangement + device chain](shots/1024x640/classic-arrangement.jpg) | ![Console Arrangement + device chain](shots/1024x640/console-arrangement.jpg) | ![Soft Console Arrangement + device chain](shots/1024x640/soft-console-arrangement.jpg) | ![Soft Console Light Arrangement + device chain](shots/1024x640/soft-console-light-arrangement.jpg) | ![Arcade Arrangement + device chain](shots/1024x640/arcade-arrangement.jpg) | ![Warm Paper Arrangement + device chain](shots/1024x640/warm-paper-arrangement.jpg) | ![Nocturne Arrangement + device chain](shots/1024x640/nocturne-arrangement.jpg) |

**Mixer**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Mixer](shots/1024x640/classic-mixer.jpg) | ![Console Mixer](shots/1024x640/console-mixer.jpg) | ![Soft Console Mixer](shots/1024x640/soft-console-mixer.jpg) | ![Soft Console Light Mixer](shots/1024x640/soft-console-light-mixer.jpg) | ![Arcade Mixer](shots/1024x640/arcade-mixer.jpg) | ![Warm Paper Mixer](shots/1024x640/warm-paper-mixer.jpg) | ![Nocturne Mixer](shots/1024x640/nocturne-mixer.jpg) |

**Device chain (EQ → Compressor → Reverb, enlarged)**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/classic-device_chain.jpg) | ![Console Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/console-device_chain.jpg) | ![Soft Console Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/soft-console-device_chain.jpg) | ![Soft Console Light Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/soft-console-light-device_chain.jpg) | ![Arcade Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/arcade-device_chain.jpg) | ![Warm Paper Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/warm-paper-device_chain.jpg) | ![Nocturne Device chain (EQ → Compressor → Reverb, enlarged)](shots/1024x640/nocturne-device_chain.jpg) |

**Piano roll**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Piano roll](shots/1024x640/classic-piano_roll.jpg) | ![Console Piano roll](shots/1024x640/console-piano_roll.jpg) | ![Soft Console Piano roll](shots/1024x640/soft-console-piano_roll.jpg) | ![Soft Console Light Piano roll](shots/1024x640/soft-console-light-piano_roll.jpg) | ![Arcade Piano roll](shots/1024x640/arcade-piano_roll.jpg) | ![Warm Paper Piano roll](shots/1024x640/warm-paper-piano_roll.jpg) | ![Nocturne Piano roll](shots/1024x640/nocturne-piano_roll.jpg) |

**Render dialog (⇧⌘R)**

| Classic (default) | Console | Soft Console | Soft Console Light | Arcade | Warm Paper | Nocturne |
|---|---|---|---|---|---|---|
| ![Classic (default) Render dialog (⇧⌘R)](shots/1024x640/classic-dialog.jpg) | ![Console Render dialog (⇧⌘R)](shots/1024x640/console-dialog.jpg) | ![Soft Console Render dialog (⇧⌘R)](shots/1024x640/soft-console-dialog.jpg) | ![Soft Console Light Render dialog (⇧⌘R)](shots/1024x640/soft-console-light-dialog.jpg) | ![Arcade Render dialog (⇧⌘R)](shots/1024x640/arcade-dialog.jpg) | ![Warm Paper Render dialog (⇧⌘R)](shots/1024x640/warm-paper-dialog.jpg) | ![Nocturne Render dialog (⇧⌘R)](shots/1024x640/nocturne-dialog.jpg) |

## Observations

- **Soft Console** — the most "rounded and friendly" of the set without being loud; pastel meters and peach keys read clearly on violet-grey; the strongest numbers (text ≥ 4.9, meters ≥ 7.9, tools ≥ 8.6). At 1024×640 it stays calm because the colour is mostly in data, not chrome. Its Light partner keeps the same identity in daylight.
- **Soft Console Light** — readable everywhere, but the low meter green is the thinnest margin of all (3.1:1); the dark display wells inside a light window are a deliberate compromise (tool colours on a light well fell under 3:1 in Studio Light).
- **Arcade** — the most colourful, best text contrast (≥ 5.9), but yellow keys and indigo everywhere get tiring in a long session, and the bevelled, sinking pads from the board need drawing the studio skin doesn't have (next step if Jorik likes it: a skin variant).
- **Warm Paper** — the best light look; vermilion accent and crimson record are kept apart (ΔE 30) by moving record to crimson and automation to violet. Pale MIDI clip bodies on cream are the weakest spot visually (notes inside small clips look washed out), and the EQ display stays a dark well.
- **Nocturne** — the closest to Classic's calm, with colour that carries meaning; passes every check with margin. Semantic colours are the tightest of the five (accent vs warn ΔE 20.6) because topaz and amber are neighbours.
- **All five** — radii are visible on keys, chips, clip headers and the dialog's buttons; panels themselves keep square area edges (layout, D35). Fonts are still Inter only (theme fonts need atlas reloads).

## Recommendation (for Jorik to choose)

1. **Soft Console (+ Light) as the candidate better default.** It is the clearest answer to D95's "colourful, rounded", it is the only experiment with a dark *and* a light version, it has the best readability numbers of everything shipped, and it keeps Classic's drawing so nothing moves. Its pastel accent is gentler than Classic's orange, so the one thing to check in real sessions is whether lit states (solo, arm, loop) stand out enough in a dense set.
2. **Runner-up: Nocturne** — if the default should stay as close to Classic as possible and only gain colour and readability.
3. Keep **Warm Paper** as the daylight option and **Arcade** as a fun look; neither is a good default (light-only / too loud).

The default stays Classic until Jorik picks. Switching the default later is one line (`--theme` default / D77).

## Checks run

- `zig build test --summary all` (full suite, see the commit for the result).
- `ui_theme_get` warnings: none for the five new looks (Classic: 2, as before).
- No new non-plughost `3daw` crash reports during the shots.
