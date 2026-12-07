# R17 — The experimental "3die" theme

Status: research only (2026-12-07), on branch `claude/r17-3die-theme`, which is built on R14 `2271f64`. Nothing here is decided, and no product code was changed.

- The theme is **experimental**. The minimal D58 base stays the default.
- Open questions are in §7.

Binding decisions:

- **D59:** deep theming covers shapes, frames, materials and colours.
- **D58:** the base aesthetic.
- **D6:** describe and link references, never copy them.
- **D36:** no UI animation.
- **D29:** everything is a token.
- **R14 §5** defines the theme format this study maps onto.

Jorik's brief:

- Start from the 3die poster, icon and yellow aesthetic.
- Research *The Age of Data* (the book and its website), current experimental UI/UX, and the machine screens in *Blade Runner 2049*.
- Gather "as many design elements and whole panel ideas as possible": logos, colours, fonts and everything else.

## Boards

All boards are self-contained HTML with no external assets. Each one has a palette switcher, and every canvas redraws in the palette chosen.

| board | content |
|---|---|
| `design/concepts/R17-index.html` | Entry point: links, strongest ideas, references, and a rack preview |
| `design/concepts/R17-panels.html` | A full "workdesk" screen (Live-style topology, D60) plus each panel on its own: top bar, arrangement, mixer, device rack, EQ, compressor, Tune, shaper, ⌘K with an orb launcher |
| `design/concepts/R17-elements.html` | Six palettes, four type pairings, the font licence table, the original **3DAW Dot** 5×7 face, four logo/wordmark ideas, a 16-icon 7×7 pixel set, frames and shapes, procedural textures, cursors/selection/focus/presence, the grid |
| `design/concepts/R17-dataviz.html` | 13 data-viz motifs: spectra (dots, binary, raw, ridge), waveforms (dots, bars, false colour), pitch trail, meters (cells, barcode), LFO orbit, gain-reduction orb, routing specimen map |

- Built by `design/concepts/src/build_r17.py` from `design/concepts/src/r17.js`.
- The 3DAW Dot face, icons and logos are bitmaps and paths drawn in this repo. No font or image files are used.

---

## 1. Summary

**What 3die looks like** (observed, §2.1):

- One loud lemon yellow on black or deep blue.
- Pixel / dot-matrix type, sometimes with glitched dropouts.
- Giant rounded lowercase navigation.
- False-colour (inverted) photography and live GPU scenes behind a minimal UI layer.
- A stacked tri-chevron mark in green, blue and amber.
- An orb with a radial menu as the audio-tools launcher.
- On Jorik's related site iori.me: a microscope-like "specimen map" with outlined mono tags, a scale bar and a live status line of counters.

**What the other references add:**

- **The Age of Data (§2.2):** data-as-material. Binary tile grids, all-caps mono, and a strict source-derived grid (Grünberger).
- **Blade Runner 2049 (§2.3):** tiered fidelity per technology class. Washed monochromes, analog grime, and the warning that "too clean, too fine" is wrong.
- **Ryoji Ikeda (§2.5):** black and white pure data with one accent. Barcodes and raw numeric columns.
- **Experimental UI (§2.4):** neo-brutalist hard borders, generative identity layers, dot-grid substrates, and HUD "bibles".

**The strongest ideas, one line each:**

1. **Yellow dot type on black.** An original 5×7 dot face (*3DAW Dot*) for every readout, with giant outlined dot words as a backdrop watermark.
2. **Specimen-map HUD.** Tracks, routing and browser items become outlined mono tags (`> VOX +3`), with a status line of live counters and a scale bar. This is the iori.me microscope language applied to a DAW.
3. **Data drawn raw.**
   - Spectra as dot columns, binary cells, or 1 px bins with a numeric column.
   - Meters as LED cells or barcodes.
   - Detected pitch as a particle scatter under the corrected line.
4. **Orb launcher.** A hold-and-drag radial device picker beside ⌘K, after 3die's audio-tools page. It is behaviour as well as look, so it is a product question (§7).
5. **Tiered fidelity.** BR2049's three tiers become three palettes by area inside one theme:
   - transport and master in *Mono Field*;
   - devices in *Lemon Signal*;
   - browser and archive in *Washed Phosphor*.

**Mapping (§6):**

- Around 60 % of the catalogue is expressible in the R14 format today (colours, shapes, frames, materials, control styles).
- The rest needs, in rough order:
  - bitmap faces;
  - more `viz` styles (dots, binary, barcode, polar orbit, trail);
  - per-area colour overrides;
  - tag/status widgets as styles;
  - text glow;
  - false-colour and hatch materials;
  - a backdrop layer;
  - custom cursors.

---

## 2. Sources and analysis

**[R]** means read or seen in the source. **[I]** means inferred. No images were copied; follow the links.

### 2.1 3die (3die.fr): Jorik's "Design, Art & Technologies Label"

Seen in a browser on 2026-12-07.

**Landing, https://3die.fr/** [R]
- A full-screen real-time 3D scene: a chrome sphere reflecting a cloudy blue sky, with white platonic solids and a torus floating on a reflective horizon.
- Nav words (web / start / shop / 3die / iori) are huge, lowercase, rounded geometric sans in bright lemon yellow, right-aligned.
- A tiny yellow label, "the age of data", sits at the top left, linking the book's website.
- The stacked tri-chevron mark (green / blue / amber) sits at the bottom left.
- The page reveals from blur to sharp on load.

**Info, https://3die.fr/info.html** [R]
- A false-colour photo (magenta-shifted sky, acid-green moss) fills the page.
- Over it, a yellow pixel-font list (design, art, technologies, websites, motion design, sound visualisations) with letters dropping out like a glitch.
- Behind that, giant outlined pixel words.
- An old CRT television shows a pixelated image.
- A small outlined mono-caps CONTACT button.

**Start, https://3die.fr/start.html** [R]
- Titled "GPU Flocking Birds".
- A particle flock radiating from a four-point star (astroid) on black.
- A link index: engines, tools (audio tools, moshine, fractal engine), art and games, studio.

**Audio tools, https://3die.fr/audio/** [R]
- "Eight instruments for iPhone and iPad."
- An orb (organic orange and cream fill with contour lines) sits on black, with 8 dots around it.
- You hold the orb and drag toward a tool to open it. A dot at the bottom left goes home.

**iori.me, https://iori.me/** [R]
- A "Flow Lenia node web": glowing organism nodes on black.
- Outlined mono-caps tags with counts (`> IRIS ENGINE +2`), with the selected one outlined in yellow.
- A bottom status line of counters (MAPPED 4/93 · POP · GEN · MIX · ON LINE).
- A "50 µm" / "100 µm" scale bar.
- A D-pad and zoom made of outlined squares.
- A find box and an INDEX button.

**What makes it work:**
1. **Restraint in the UI layer.** A few words, one colour, all richness in the rendered world behind.
2. **One signal colour.** Lemon yellow against deep blue or black, with nothing competing.
3. **Scale contrast.** Giant nav words against tiny labels.
4. **Material honesty.** Real-time GPU, chrome and photo rather than drawn decoration.
5. **Lab instrumentation as chrome** (iori.me): tags, counters, scale bars.
6. **Playful interaction metaphors:** the orb, flocking.

**The "poster":** I did not find a 3die poster on the site (§7, Q1). The poster and icon references here are the site, the chevron mark, the yellow, and the pixel type.

### 2.2 *The Age of Data*: book and website

- **The book:** *The Age of Data: Embracing Algorithms in Art & Design*. [R]
  - Edited and designed by **Christoph Grünberger**.
  - Niggli Verlag (Braun Publishing AG), 2021: 400 pp, 245×289 mm, casebound, edition 02.
  - 40 artists and studios.
  - Each project is shown as vision, then code, then implementation problems, then finished work, with interviews.
  - Sources: https://www.theageofdata.net/ and https://www.slanted.de/?p=793359
- **Covers:** Refik Anadol made the master cover art. Special-edition dust covers are by Daito Manabe, Tina Touli, FIELD, Brendan Dawes, Praystation (Joshua Davis) and OFFF. [R] https://www.theageofdata.net/post/699830642889965568/the-age-of-data-special-edition-dust
- **The website** [R]:
  - A black, all-caps, mono feed (Tumblr-based) with a minimal bottom bar (THE AGE OF DATA · SEARCH · ARCHIVE · arrows).
  - The splash shows a spread of monochrome **binary pixel-tile grids**: pattern blocks of on/off cells with code overlaid.
- **Related:** Grünberger's *Analog Algorithm: Source-Related Grid Systems* (Lars Müller, 2019) builds forms, fonts, logos and patterns from rule-based grids. [R] https://www.lars-mueller-publishers.com/analog-algorithm
- **Why it works:**
  - Data is treated as a material.
  - One structure, swappable skins (the dust jackets).
  - Rule-based grids make type, icons and patterns one system.

### 2.3 *Blade Runner 2049* screen graphics

- **Studio:** Territory Studio, London.
  - More than 100 assets across 15 sets, played back live on set.
  - Team: David Sheldon-Hicks, Andrew Popplestone, Peter Eszenyi; supervising art director Paul Inglis. [R]
  - Sources: https://territorystudio.com/project/blade-runner-2049/ · https://vfxblog.com/2017/11/08/a-visual-journey-through-the-screen-graphics-of-blade-runner-2049 · https://www.engadget.com/2017-10-20-designing-the-technology-of-blade-runner-2049.html
- **Brief:** "abstract, organic, optical, physical" [R, vfxblog].
- **Three technology tiers** [R] https://cgw.com/Press-Center/Web-Exclusives/2018/Communicating-the-Abstract-in-Blade-Runner-2049.aspx
  - **Wallace Corp:** monochrome black and white built from dots and triangles, with no standard labels or icons.
  - **LAPD:** chunky, blue-tinged, a limited palette with screen burn.
  - **Street:** dilapidated, the tools most people use.
- **Specific screens:**
  - **Baseline:** washed green imagery on 4:3 CRTs. Macro photographs of dried grapefruit stand in for the optic nerve.
  - **Morgue:** stepped magnifications slide like physical lenses, in a turquoise tint.
  - **Denabase:** microfiche, projector and card files mixed with database UI.
  - **Spinner:** warping, ghosting and colour degradation.
- **Process** [R]: analog texture first. The team printed, drew on, crumpled and re-scanned material, and macro-photographed real objects. Engadget's rule: if anything got "too clean, or too fine", it was wrong.
- **Why it works:**
  - Fidelity matches role.
  - One washed tint per screen family.
  - Physical texture keeps digital UI from feeling sterile.
  - Optical metaphors for zoom.

### 2.4 Experimental UI and UX, 2023–2026

- **Neo-brutalist web:** hard 2–3 px borders, flat colour, offset shadows with no blur. [R] https://www.nngroup.com/articles/neobrutalism/ (from search excerpts)
- **FIELD.io generative identities:** IBM watsonx is a "living" identity, and OVO turned data into a collective artwork. [R] https://field.io/work/ibm-watsonx
- **Refik Anadol, *Unsupervised* (MoMA):** fluid "data pigment" fields. [R] https://refikanadol.com/works/unsupervised/
- **GMUNK, *Oblivion*:** a dot-grid substrate, thin details, white with red for alerts. [R] https://motionographer.com/2013/04/19/bradley-g-munkowitz-oblivion-screen-graphics/
- **Cantina Creative / Jayse Hansen:** a HUD "bible" that documents every component, plus a neutral-to-battle mode switch. [R] https://www.hudsandguis.com/2013/05/15/the-avengers/
- **Perception, *Black Panther*:** tactile particle displays. [R] https://www.fastcompany.com/40518344/black-panther-perception
- **A category reference only:** colour-coded hardware knobs mapped to on-screen colours (OP-1). [R] https://en.wikipedia.org/wiki/Teenage_Engineering_OP-1

**Moves that transfer:**
- Hard borders.
- A dot-grid substrate that doubles as a snap indicator.
- One colour per control, repeated on its trace.
- An optional generative identity layer (off by default).
- A HUD bible: this catalogue plus the theme file.

### 2.5 Ryoji Ikeda, *datamatics*

- *datamatics* aims to "materialise pure data". It uses black and white with sharp colour accents, and every pixel is computed. [R] https://www.ryojiikeda.com/project/datamatics/
- *test pattern* turns sound and text into barcodes and 0/1 patterns. [R] https://www.forma.org.uk/projects/test-pattern
- **Moves for a DAW:**
  - 1 px bins.
  - Barcode meters with 0.5 dB steps.
  - Numeric value columns.
  - One accent reserved for values that change live.
  - Flashes synced to transients: off by default, flash-rate limited, and needing a D36 decision.

---

## 3. Principles for the 3die theme

1. **One signal yellow, everything else in service.**
   - Yellow (`ink`) marks set values, readouts and the selected object.
   - A second "hot" colour, magenta in Lemon, marks danger and gain reduction only.
   - Tool accents come from the chevron family: green, blue, amber.
2. **The UI layer stays thin; the richness is data.** Panels are black wells with hairlines and dot type. Spectra, waveforms and pitch carry the visual load.
3. **Instrument chrome, not ornament:**
   - tags with counts;
   - status lines of live counters;
   - scale bars;
   - module codes (`EQ 01`);
   - corner brackets.

   Every one of them carries information.
4. **One source grid.**
   - The dot cell is the unit for type, icons and frames.
   - Chamfers come in multiples of 4.
   - Module heights come in multiples of 24.
   - The theme rescales the grid as one number.
5. **Fidelity by tier.** One theme, three tints by area:
   - Mono Field for transport and master;
   - Lemon for devices;
   - Phosphor for browser and archive.
6. **Texture is earned (BR2049).** False-colour fields, scanlines and grain go only where they mean something:
   - a CRT bezel for previews;
   - false colour for clips in "photo" mode;
   - never behind text you must read.
7. **D36 holds.** Glitch dropouts, glow and particle bursts are static or data-driven. The site's blur reveal, flocking and orb drag would each need their own decision.

---

## 4. Element catalogue

### 4.1 Palettes (proposals)

`R17-elements.html` shows each palette in full: bg, panel, well, line, ink, ink2, text, dim, hot, cool, and six accents.

| palette | idea | bg / well | ink | hot | accents |
|---|---|---|---|---|---|
| **Lemon Signal** | 3die yellow on black, chevron accents | `#050505` / `#000000` | `#f2ee3a`* | `#ff3fd0` | `#a8e03a #5fd38a #6ab7f0 #f5b84a` |
| **Specimen** | iori.me organisms: pastel glows on deep black | `#030306` / `#000000` | `#f6e96b` | `#ff7ac8` | `#7af0ff #b48cff #8dffb0 #ffb38a` |
| **Amber Record** | warm terminal, one cyan accent | `#0a0704` / `#060402` | `#ffb000` | `#ff7a1a` | `#ffd27a #39d0ff #ffe7b8` |
| **Washed Phosphor** | washed CRT green (archive/browser tier) | `#060a08` / `#030604` | `#b8f5c8` | `#f2ee3a` | `#8fd6e6 #ff8a5a #c8e6a0` |
| **Mono Field** | black and white pure data, one red | `#000000` | `#ffffff` | `#ff2a2a` | `#f2ee3a` only for "live" |
| **Paper Data** | the book: black on paper, one yellow | `#efede6` / `#ffffff` | `#111111` | `#ff2e88` | `#e8d500 #1f6bff #00a86b` |

\* The 3die yellow was **eyeballed from the screen, not sampled from files.** Jorik should supply the exact brand value (§7, Q2).

### 4.2 Type

**Pairings** (on `R17-elements.html`):

| pairing | faces | why |
|---|---|---|
| **A · Signal mono** | Space Mono for labels and values, Space Grotesk for words, 3DAW Dot for readouts | Closest to 3die's yellow pixel type |
| **B · Rounded + data** | Nunito or Varela Round for big lowercase titles, Martian Mono for data | The 3die landing-page voice |
| **C · Terminal** | Departure Mono for the status line and HUD, Doto for readouts, JetBrains Mono for values | Phosphor and Ikeda columns |
| **D · Wide tech** | Unbounded or Archivo at wdth 125 for headers and wordmark, Space Mono for the rest | Spaceship-console headers with no proprietary extended faces |

**Licences**, verified against google/fonts `METADATA.pb` / `OFL.txt` and upstream repositories:

| font | licence | bundle in AGPL app | note |
|---|---|---|---|
| Space Mono, Space Grotesk | OFL 1.1 | yes | VF (Grotesk) |
| Doto | OFL 1.1 | yes | VF with ROND (dot roundness) and wght |
| Nunito | OFL 1.1 | yes | VF, no RFN |
| Varela Round | OFL 1.1, **RFN** | yes, **unmodified only** | no subsetting without renaming |
| Unbounded, Archivo, Martian Mono, JetBrains Mono, Handjet, Sixtyfour, Workbench, Silkscreen, Kode Mono | OFL 1.1 | yes | Sixtyfour/Workbench have BLED and SCAN axes, which need variable-axis support |
| Departure Mono, Commit Mono | MIT | yes | keep the notice |
| Comfortaa, Quicksand, IBM Plex, Orbitron, Share Tech Mono, Monaspace | OFL 1.1, **RFN** | yes, unmodified | |
| Monument Extended, Eurostile | **proprietary** | **no** | free stand-ins: Unbounded, Archivo Expanded, Michroma, Tektur |

How the licences sit alongside AGPL:
- OFL fonts ship with their `OFL.txt` and stay under OFL; they are not relicensed to AGPL. Say so in the NOTICE file.
- Pixel fonts (Departure Mono, VT323, Silkscreen) need integer multiples of their grid.

**3DAW Dot** (original, in this repo): a 5×7 dot face covering A–Z, 0–9 and `- . : / + % > # = * ▸ ·`. It has four styles:

| style | use |
|---|---|
| square | labels |
| round | big readouts |
| LED | off-dots lit at 8 % (transport) |
| glitch | static 12 % dropouts |

- An outlined giant variant works as a backdrop watermark.
- Because it is our own bitmap, it needs no licence review, scales at integer cells, and can sit in the glyph atlas as a generated face.

### 4.3 Logos and wordmarks for 3DAW (original)

All four are on `R17-elements.html`:

1. **Dot wordmark:** "3DAW" in 3DAW Dot at 6 px cells.
2. **Three signals:** three stacked waveforms form a "3", next to "daw" in rounded lowercase.
3. **Iso cube:** an isometric cube (3D) with meter bars cut into the right face, next to "3daw".
4. **Four-point star and spaced mono:** a glowing astroid star (after the 3die flock origin) with "3DAW / OPEN AUDIO WORKSTATION".

The top bar on the boards also uses the **3die tri-chevron** next to the wordmark, as a family link. Whether 3DAW may carry 3die's mark is Jorik's call (§7, Q3).

### 4.4 Icons

- A 16-icon 7×7 pixel set: play, stop, rec, loop, metro, eq, comp, tune, shaper, mixer, browse, search, node, star, midi, cpu.
- One cell grid, matching 3DAW Dot.
- rec is the only icon in hot.

### 4.5 Frames and shapes

- Chamfer 10.
- Notch 16.
- Corner brackets.
- Dot title with module code and a dotted rule.
- Specimen tags (outlined, a 2 px colour spine, `> NAME +n`).
- A CRT bezel: rounded inner screen, false-colour field, scanlines.

### 4.6 Textures and materials (all procedural)

- Binary tiles (Age of Data).
- False-colour field (3die info page).
- Scanlines with glowing dot text.
- Contour orb (audio tools).
- Particle burst around a star (3die start page).

### 4.7 Cursors, selection, focus, presence

- Crosshair with coordinates (bar.beat.sixteenth · Hz).
- Bracket selection: four corners plus a 10 % fill.
- Marching dots, drawn as a static dashed outline.
- Hatched region.
- Focus as an **inverted block** (ink fill, black text). It is a strong focus style that is never hidden, which satisfies D57.
- A presence cursor plus a tag in the collaborator's colour (A5).

### 4.8 Grid

- UI unit: 4 px.
- Dot cell steps: 1.6 / 2.2 / 4 px.
- Gutters: 8.
- Chamfers: 6 / 10 / 12 / 16.
- Module heights in multiples of 24.

This is a "source-related grid" in Grünberger's sense: type, icons and frames come from the same cell.

### 4.9 Data-viz motifs (`R17-dataviz.html`)

| motif | what it is | from |
|---|---|---|
| Spectrum · dot columns | LED dot matrix with the top cells hot and a glowing EQ sum | 3die pixel type |
| Spectrum · binary cells | energy shown as cell density | Age of Data |
| Spectrum · raw + data column | 1 px bins plus a numeric Hz/dB column with one hot row | Ikeda |
| Spectrum · stacked ridge lines | history as occluding lines, newest in ink | data-art |
| Waveform · dots | peak dots in ink, body at 45 % | 3DAW Dot |
| Waveform · RMS-in-peak bars | a peak ghost with the RMS in ink | — |
| Waveform · false colour | colour taken from a procedural field | 3die info page |
| Pitch · particle trail | detected pitch as a hot scatter, corrected pitch as a solid line, notes as outlined capsules with dot names | — |
| Meters · cell stacks | LED segments, with GR hanging from the top | — |
| Meters · barcode | 1 px bars at 0.5 dB steps with a hot peak line | Ikeda |
| LFO / shaper · orbit | one cycle drawn in polar form, a 16-step dial, a radial playhead | — |
| GR · orb | a radial GR history around a dot readout | — |
| Routing · specimen map | glowing nodes, outlined tags, a scale bar | iori.me |

### 4.10 Whole panels (`R17-panels.html`)

**Workdesk (1290×830):** the Live-style topology (D60) in the theme.

- **Top bar:**
  - chevrons and dot wordmark;
  - outlined transport;
  - LED position and tempo;
  - a status line (CPU · PEERS · MCP · SR);
  - an outlined ⌘K key.
- **Browser:** specimen tags with counts, and a routing specimen map.
- **Arrangement:** tag track headers, mixed waveform styles per track, an ink playhead, and a "1 BAR" scale bar.
- **Mixer:** LED-cell meters, slim faders, and outlined M/S buttons with the active one in ink.
- **Device rack:**
  - **EQ:** dot spectrum, diamond handles, a hot tag on the selected band, dot readouts.
  - **Comp:** transfer curve plus GR orb.
  - **Tune:** pitch trail.
  - **Shaper:** LFO orbit.
- **Watermark:** giant outlined "3DAW" dot letters behind everything.

**Panels on their own:** top bar, arrangement, mixer, EQ, compressor, Tune, shaper, rack, and ⌘K.

- **⌘K:** a notch frame, brackets, the inverted selection block, mono prefixes (D50).
- **Orb launcher** beside it: hold and drag toward one of 8 dots.

---

## 5. How it fits the D58 base and D60 presets

- The theme is a **stack on the base**: `base:raw` ← `3die`, optionally ← `3die/tiers`.
- It changes no layout. The workdesk board is drawn on the Live-style topology, so D60 presets still apply.
- The orb launcher and the specimen map in the browser are **new widgets or behaviours, not theme properties**. They need product decisions (§7).

---

## 6. Mapping onto the R14 theme format (D59)

**✓** = expressible with R14 §5.2 keys today. **+F** = needs a format addition. **+R** = needs renderer work beyond R14 §6.

| element | status | how / what is missing |
|---|---|---|
| Palettes (all six) | ✓ | `color.*`, `tool.*`, `family.sets` |
| Tool accents from the chevron family | ✓ | `family: { use: "chevron", sets: {...} }` |
| Tiered palettes by area (transport / devices / browser) | +F | Qualifiers exist for `shape` but not for `color`. Add `color` under qualifiers: `"area[transport]": { "color": {...} }`. Renderer: none (tokens resolve per element). |
| Chamfer / notch frames, brackets, foot ticks, dot rule | ✓ | `shape`, `frame.device.brackets`, `frame.header.rule: "dots"` |
| CRT bezel (rounded inner screen) | ✓ / +R | Shape is ✓. The screen effect is a `material: scan` on a `display`. Barrel distortion is not planned. |
| Specimen tags (`> NAME +n`, colour spine) | +F | New `label.style: "tag"` for track headers, chips and browser rows, with `{ prefix: ">", count: true, spine: 2 }`. Renderer: plain rects and glyphs. |
| Status line of counters | +F | `area.footer.style: "status"`, a list of MCP-readable counters. The widget exists in principle (D13 values). |
| Scale bar instead of ruler label | +F | `ruler.style: "scalebar"` |
| 3DAW Dot face (square / round / LED / glitch) | +F +R | `type.readout: "bitmap:3daw-dot"` with `{ style, cell }`. Renderer: generate the atlas face from 5×7 bitmaps at each cell size (trivial), or draw dots as instances (an arc/rect per dot; a 6-char readout is about 120 instances). LED off-dots and glitch are style flags. |
| Outlined giant dot watermark | +F +R | `backdrop: { kind: "text", text: "3DAW", face: "bitmap:3daw-dot", stroke: true, alpha }`. Drawn once into the backdrop layer. |
| Fonts (Space Mono / Grotesk, Nunito, Doto …) | ✓ / +R | `type.*` keys exist. Renderer: load theme fonts into the atlas at theme load (R14 §6.2). Variable axes (Doto ROND, Sixtyfour SCAN) need FreeType variable-font support. |
| Icons (7×7 pixel set) | +F | `glyphs: "bitmap:r17-pixel"`, a whole-set swap. Renderer: the same bitmap-face path. |
| Glow on text and readouts | +R | Extend the alpha-0 additive glow (R14 §6.2) to glyph instances: sample the atlas with a wider footprint, or keep a blurred copy of the atlas. Key: `type.readout.glow`. |
| Inverted focus block | +F | `focus.style: "invert"` (guard rail: must stay ≥ 4.5:1). |
| Bracket selection, hatched region, marching-dots outline | +F +R | `selection.style: "brackets" \| "hatch" \| "dots"`. Renderer: a hatch material (procedural) and dashed strokes (rect SDF v2 dash). |
| Binary tiles, false-colour field, contour, particle burst | +F +R | New `material.kind`: `binary`, `field`, `contour`, `particles`, all procedural with a seed in the shader. `field` and `particles` are the most expensive (§6.1). |
| Spectrum styles: dots, binary, raw + data column, ridge | +F +R | `viz.analyzer: "dots" \| "binary" \| "raw" \| "ridge"`. Dots and binary are cell instances, or one `plot` in a "cells" mode. Raw is the plot line mode plus a numeric column widget. Ridge is N plots with occluding fills (history buffer). |
| Waveform styles: dots, RMS-in-peak bars, false colour | +F +R | `viz.waveform` (clips use the D49 shader): new modes in `audioBody` for cell-quantised dots and field colour. |
| Pitch trail | +F +R | `viz.pitch.detected: "scatter"`. A plot mode that dithers samples into dots (deterministic hash). |
| Meter cells / barcode | ✓ / +F | `control.meter.style: "led"` exists. Add `"barcode"` (1 px steps) and `peak: "line"`. |
| LFO orbit (polar) | +F +R | `viz.shape: "polar"`. Plot kind gets a polar transform (θ = phase, r = value). |
| GR orb | +F | `viz.gr: "orb"`. The arc kind draws radial ticks. |
| Orb launcher, specimen-map routing | — | **Not theme**: these are new widgets with behaviour (product decisions, §7). A theme could only restyle them. |
| Particle flock, blur reveal, glitch flicker | — | **Animation**: each needs its own D36 decision. Static variants are in the catalogue. |
| Custom cursors (crosshair with coordinates) | +F +R | `cursor.set: "<id>"` plus a coordinate readout overlay (UI drawn, not OS cursor). |
| Live 3D backdrop (3die landing) | +F +R | R14 §5.3 `backdrop: { kind: "scene" \| "shader" }`. A separate render pass before the UI. |

### 6.1 Renderer costs beyond R14 §6

- **Dot readouts as instances:** 35 dots per character. A rack of four devices with five readouts each is about 3 k instances, roughly 0.15 ms of GPU time.
  - A generated atlas face cuts that to 1 instance per character.
  - Recommendation: use the atlas, and keep the instance path for the LED off-dots look.
- **Cell analyzers:** 72×28 cells = 2 k instances per EQ, or one plot quad in "cells" mode computing the cell in the fragment shader. Recommend the latter: same cost as a line plot.
- **Procedural materials:**
  - binary, contour, hatch: a few ALU ops per pixel;
  - `field`: sum of 6–10 radial blobs, about 20 ops per pixel; fine on panel-sized areas, avoid full-screen at 2×;
  - `particles`: precompute to a texture at theme load.
- **Text glow:** a blurred atlas copy costs one extra R8 texture (same size as the atlas) and is computed once.
- **Ridge spectrum history:** N = 14–32 plots per frame from a ring buffer. Each plot is cheap, so the total is about 0.1 ms.

All of these fit R4's ≤ 4 ms UI budget with room to spare. The live 3D backdrop is the only open-ended cost; it should be capped by `analyzer.fps`-style throttling.

---

## 7. Open questions for Jorik (grill round)

1. **The 3die poster.** Which poster is meant? Please share the file or a link. It was not on 3die.fr, so the "poster" input here is the site, the chevron mark, the yellow and the pixel type.
2. **The exact 3die yellow** (and the chevron greens, blues and amber). Please give the brand values; `#f2ee3a` is eyeballed.
3. **3die marks in 3DAW.** May the 3DAW theme carry the 3die tri-chevron or other 3die assets? Under which licence, given AGPL app and MIT SDK? Or should the theme only *echo* 3die with original marks (the four logo ideas)?
4. **A 3DAW logo at all?** Should one of the four wordmark ideas be developed into the product mark, or is the logo a separate round?
5. **Which palette leads?**
   - Lemon Signal (recommended)?
   - Specimen, Amber Record, Washed Phosphor, Mono Field or Paper Data as built-in variants?
   - Tiered by area inside one theme?
6. **Type.**
   - Which pairing: A Signal mono, B Rounded + data, C Terminal or D Wide tech?
   - Should 3DAW Dot be our own readout face, in this theme only or also as an option in the base?
7. **The orb launcher.** Should it be a real feature, a radial device/tool picker next to ⌘K? If so, it needs a behaviour spec and an MCP mapping (D13/D32).
8. **The specimen map.** Should routing and the browser get a node-map view in the iori.me style? It is close to D12's node view; is it a view mode or theme only?
9. **Animation.**
   - The 3die language uses motion: blur reveal, flocking, glitch.
   - Which of these, if any, gets a D36 exception, and only inside this experimental theme?
   - Or stay with static variants?
10. **Live backdrop.**
    - May the theme run a live GPU scene behind the UI (3die landing, flocking)?
    - Off by default, paused in performance mode?
    - What is the CPU/GPU budget cap?
11. **False colour on audio.** Should clip waveforms get a "false colour" view mode next to D49's modes, or stay theme-only?
12. **Ship as built-in?** Should "3die" ship as a built-in experimental theme, or as an example package outside the core install?
13. **Flashes synced to transients** (Ikeda). Should they exist at all? If yes: opt-in, rate-limited for photosensitivity, and needing a D36 decision.
