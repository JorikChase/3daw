# 3die look (D79, R17)

3DAW's experimental 3die theme, built on the shared instrument drawing (`skin.zig`) plus the
3die-only extras in `src/ui/die.zig`. **Classic stays the default.** Pick 3die like any other
look: ⌘K `Theme: 3die · …`, `ui_theme_set {"id":"3die"}`, or `3daw --theme 3die`.

## Variants

| id | name | what |
|---|---|---|
| `3die` | **3die · Lemon Signal** | yellow dot type on black, chevron-family accents (green, blue, amber), hot magenta for danger and GR |
| `3die-specimen` | 3die · Specimen | pastel organism glows on deep black (iori.me) |
| `3die-amber` | 3die · Amber Record | warm terminal amber, one cyan accent |
| `3die-phosphor` | 3die · Washed Phosphor | washed CRT green (the archive tier) |
| `3die-mono` | 3die · Mono Field | black and white pure data; red = danger, yellow only for live values |
| `3die-paper` | 3die · Paper Data | light: black on paper with one yellow (*The Age of Data*) |

Each variant `extends` `3die`, which extends `studio-dark`. The files are in `design/themes/3die*.json`.

## What 3die adds (theme keys)

| key | value | effect |
|---|---|---|
| `skin` | `die` | the instrument drawing, plus the extras below |
| `type.numerals` | `dots` | readouts in **3DAW Dot**, an original 5×7 dot-matrix face drawn as shape instances, with lit LED off-dots and glow. Non-dot characters fall back to the font |
| `control.tab` | `tag` | module, editor and clip titles as `> NAME` specimen tags with a colour spine |
| `die.status` | bool | top bar: tri-chevron mark and a status line of live counters (`VIEW · TRK · CLIPS · CPU`), clipped to the space before the look key |
| `die.specimen` | bool | browser: folders as `> FOLDER +n` tags; empty space below the rows shows the library as a specimen map (a glowing node per folder sized by its count, plus a scale bar) |
| `die.orb` | bool | ⌘K: a radial orb launcher next to the list. The top 8 results sit on a ring; each dot is a real result node (`palette.orb.<i>`, same tag as `palette.item.<i>`), so click, MCP and ⏎ behave the same |
| `die.watermark`, `die.watermark.alpha` | text, 0..1 | giant outlined dot letters behind the arrangement lanes |
| `die.round` | bool | round dots or square cells for readouts |
| `die.chevrons` | 3 colours | the mark's colours, also the browser tag palette |
| `die.hot` | colour | second ink for danger / GR / clipping in the analysis tools |

The rest is ordinary theme data:

- chamfered device frames with brackets and a dot material;
- LED cell spectra and GR;
- dot waveforms;
- diamond handles;
- per-tool accents (`tool.*`, plus the new `tool.analyzer`).

## Panels covered

Each variant has screenshots of these panels in `docs/theme/3die/<variant>/`:

- **Workspace** (Arrange + Session preset, `workspace.jpg`):
  - top bar with chevrons, status line, dot readouts;
  - browser with tags and the specimen map;
  - arrangement with tag clip titles and the watermark;
  - rack summaries.
- **Arrangement** maximised (`arrangement.jpg`).
- **Automation** lanes on Vox (`automation.jpg`).
- **Mixer** (`mixer.jpg`): new skinned strips, shared by every instrument look. Framed strips in the track colour, tag titles, themed M/S keys, pan, gain bar and LED meters. Same rects and MCP nodes as before.
- **Piano roll** (`piano_roll.jpg`): new skinned path, shared by every instrument look:
  - plate and well keys, with a neon spine on C;
  - notes as velocity-weighted fills with a hairline in the clip colour, note names in 3die;
  - LED velocity stems.
- **Tool editors** as full editor areas (D67): `eq`, `compressor`, `reverb`, `shaper`, `tune`.
- **Analysis tools** as full editor areas: `scope`, `correlation`, `spectrum`, `loudness`, `width` (below).
- **⌘K with the orb launcher** (`palette.jpg`).
- **Dialog**: the Join dialog (`dialog.jpg`).

Regenerate them by driving a running app:

```bash
zig build && ./zig-out/bin/3daw --theme 3die --port 7491
python3 -I scripts/die_shots.py --port 7491
```

Shots are stored as 1280 px JPEGs (q76) to keep the repo small.

## Analysis tools (every look, not only 3die)

Five native devices are available from ⌘K and over MCP `device_add` with kind `scope`,
`correlation`, `spectrum`, `loudness` or `width`.

**How they behave:**
- **Audio passes through untouched.**
- The rack shows them compactly; a tool area (`area_set {editor:"tool", device}`) shows them full size.
- Controls are the standard fx parameter rows: same hit targets, hover/press states, `device.param.<i>` ids and `set_fx_param` commands.
- Each display is one `meter` node (`<device>.display`) whose value is JSON with the live numbers: correlation, width, balance, LUFS, LRA, true peak, spectrum peak.

| device | shows | params |
|---|---|---|
| Vectorscope | goniometer, three styles: **Lissajous dots**, **polar** (folded half-disc), **phosphor trail** (interpolated dots fading with age, glowing head); L/R/M/S graticule; correlation bar | Style, Gain, Auto Gain, Persistence |
| Correlation | big readout, −1…+1 needle bar (negative side in warn), history | Window, History |
| Spectrum | log 20 Hz–20 kHz, tilted, instant attack / smooth release, peak hold; **spectrogram** below (cells aggregate rows and bins so the instance count stays small) | View (Spectrum / Spectrogram / Both), Channel (Mid / Side / L / R), Slope, Range, Speed |
| Loudness | EBU-scale M and S bars (0 LU = target); **integrated** LUFS large; momentary, short-term, **LRA** and **true peak** (dBTP, 4× oversampled); short-term history with the target line | Target, Scale (EBU +9 / +18), Reset (any change clears I, LRA, maxima) |
| Stereo Width | stereo field: a fan centred on the balance, as wide as the width; width per band (lows < 250 Hz, mids, highs > 4 kHz) | Window, Bands |

**Engine side** (`src/engine/fx.zig`, `src/dsp/analysis.zig`):
- Each device owns a lock-free stereo tap (8192 samples, single writer).
- The loudness device runs the BS.1770 meter on the audio thread, so integrated loudness and LRA never miss audio when the UI is slow or hidden.
- The app analyses each tap on the UI thread (`App.analysisViews`, about 1–2 FFTs of 4096 per device per frame) and publishes `Status.analysis`.

**Maths and tests** (all in `zig build test`):
- `src/dsp/loudness.zig`:
  - K-weighting for any sample rate;
  - stereo 1 kHz at −23 dBFS reads −23.0 LUFS (M, S, I) at 48 and 44.1 kHz;
  - relative gate (−36/−23/−36) and absolute gate;
  - LRA 10 LU for the −20/−30 dBFS case;
  - inter-sample true peak (0 dBTP where samples read −3 dBFS).
- `src/dsp/stereo.zig`:
  - correlation +1, −1 and ~0 for 90° and noise;
  - width 0 for mono and 1 for 90°;
  - balance;
  - goniometer and polar mappings.
- `src/dsp/analysis.zig`:
  - the tap's window order;
  - a full-scale sine reads 0 dB in its bin;
  - a mono tap gives +1 correlation and zero width.

**Exports and web:**
- `.als` export writes an analysis device as a neutral Utility ("3DAW Meter (not exported)").
- The web build lists the devices in its palette, but does not fill `Status.analysis` yet, so its panels show "no signal".

## Orb launcher: input

- **Mouse:** hold the hub (`palette.orb.hub`), drag toward a dot. The dot nearest the drag direction and the list selection light up live; release runs it. Drags inside 14 pt run nothing.
- **Keyboard:** ← / → walk round the ring (the top 8 results, wrapping); ⏎ runs the lit dot. ↑ / ↓ still move through the list.
- **MCP:** `ui_drag {"from":"palette.orb.hub","to":"palette.orb.<i>"}`, or `ui_click` a dot.

## Web build

The analysis devices show live data in the browser build too. The engine taps fill on the AudioWorklet thread, and `web/main.zig` analyses them per frame with the same `dsp.analysis` code as the desktop app. Checked with `zig build web`, `python3 scripts/web-serve.py` and `?demo`.

## Known gaps

- Paper Data: track names and tags are now darkened to at least 3:1 against their background. Clip-title text on very pale clip tints is still light.
