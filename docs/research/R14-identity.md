# R14 — Visual identity, design language and theme system for 3DAW's tools

**Status:** research only. This is revision 3 (2026-12-07). Nothing below is decided until Jorik picks. Open questions are in §9. No product code was changed.

**What changed in revision 3.** Jorik saw the revision-2 takes (Raw, Signal, Instrument) side by side and found them "all completely identical": they differed only in details. So this revision redoes them as **three looks that differ in the big things**:

- density and grid
- panel shape language
- how colour is used
- type scale
- control form
- how data is drawn

All three draw the **same content**.

It also applies Jorik's latest choices:

- Powerful tool UIs live in **full, resizable editor areas**, with a compact summary in the rack.
- **Panels can float and detach.**
- Clips can be **linked**, and tracks have **playlists** (takes).

Binding inputs:

- **D58:** base aesthetic is *data + neon + brutal, sci-fi instrument panels*, minimal by default.
- **D59:** deep theming covers shapes, frames, materials and colours.
- **D60:** workspace presets, with the Live-style layout as the baseline.
- **D6/D44:** topology and features only, never trade dress.
- **D26, D29, D35, D36, D53, D55, D57** as before.

R17 (on branch `claude/r17-3die-theme`) holds the experimental 3die theme.

## Boards and renders

The boards are self-contained HTML files.

The browser pane does not run JavaScript for local files, so every board is also rendered to PNG with headless Chrome. Re-render with:

```bash
python3 design/concepts/src/build_looks.py --render
```

| look | board | render |
|---|---|---|
| A · **Terminal** | `design/concepts/R14-look-terminal.html` | `design/concepts/renders/R14-look-terminal.png` |
| B · **Field** | `design/concepts/R14-look-field.html` | `design/concepts/renders/R14-look-field.png` |
| C · **Console** | `design/concepts/R14-look-console.html` | `design/concepts/renders/R14-look-console.png` |
| all three workspaces stacked | `design/concepts/R14-looks-compare.html` | `design/concepts/renders/R14-looks-compare.png` |
| theme system (D59): same panels in the base and in an exploratory theme, plus the full theme file | `design/concepts/R14-themes.html` | — |

Each look board shows the same six things:

1. A **Live-style workspace** containing:
   - a top bar
   - a browser
   - an arrangement of 5 tracks with linked clips (link groups A, B, C) and playlist/take counts
   - compact rack summaries (EQ, compressor and, in two looks, Tune)
   - one editor **detached as a floating window**
2. The **EQ** as a full editor area.
3. The **compressor** as a full editor area.
4. **Tune** as a full editor area.
5. The **shaper** as a full editor area.
6. An area header on each editor with detach, split or full-screen, and close.

How the boards are built:

- Built by `design/concepts/src/build_looks.py` from `design/concepts/src/looks.js`.
- Each look has its own drawing code; only the data (filter maths, compressor, pitch, shaper curve) is shared.
- Render fonts are macOS system stand-ins: Menlo, Avenir Next, DIN Alternate. Shipping fonts are in §4.4.

Superseded:

- The revision-2 take boards (Raw, Signal, Instrument) are at commit `2271f64`.
- The revision-1 directions (Lumen, Prism, Overprint) are at commit `776c80c`.

---

## 1. Summary

**The three looks**, one line each:

- **A · Terminal.** Ultra-dense terminal grid: black, 1 px hairline boxes with inset titles, a dot grid, 10 px mono, monochrome plus one acid neon. Numeric drag fields and tables replace knobs; data is 1 px lines and raw number columns.
- **B · Field.** Airy and borderless, with big type. Each tool is a solid neon colour field with its data drawn on it in black as filled terrain. Numbers run 56–110 px, controls are fat sliders and pill chips, and the cards float with no outlines.
- **C · Console.** Framed instrument modules: heavy chamfered frames with notches and screws, a different neon per tool, LED cell matrices for spectra, waveforms and gain reduction, 7-segment readouts, and big glowing dials with lit tick rings.

**Theme system (D59).** A theme is a data file that extends `design/tokens.json`. It changes colours, families, shape per element class, frames, materials, control styles, type and data drawing. It cannot change:

- layout
- element ids
- hit-target sizes
- semantics

The three looks show how far apart themes must be able to go. They also add requirements to the format (§4.5):

- a **density** scale, not only colours and shapes
- **control form** per parameter (field, slider, dial)
- **data-drawing styles** (line, terrain, cells)
- **type ramps** well beyond D35's 11 px

**Renderer.** Every look needs the same core:

- a `plot` kind (curves, fills, glow)
- a rect SDF v2 (per-corner chamfer, stroke)
- an `arc` kind

Beyond that:

- **Terminal** adds dot-grid and hairline snapping.
- **Field** adds large display type faces and rounded cards.
- **Console** adds LED-cell plots, a 7-segment glyph set and lit tick rings.

All of it is within budget (§6).

**Layout presets (D60).** The Live-style layout is the baseline and test fixture. Pattern-style (FL-like) and edit/mix-style (Pro Tools-like) are presets on the D27 area model.

---

## 2. Survey: what the respected plugin UIs do

Gathered from vendor manuals and pages, reviews and designer interviews (December 2026).

- **[R]** means read in the cited source. **[I]** means inferred or general knowledge, to be checked against the product.
- Images are not copied; follow the links.
- Sources that could not be reached: fabfilter.com/company, the ShaperBox 3 manual PDF, the Parallel Aggressor product page, polyversemusic.com, minimal.audio, the Sonnox Claro page and manual.goodhertz.com.

### 2.1 Third-party bundles

**FabFilter (Pro-Q 4, Pro-C, Pro-L 2, Pro-MB, Saturn)**
- Software-native rather than hardware-mimicking. Features appear "when you need them" (progressive disclosure) [R]. Band controls float next to the selected band [R].
- Colour codes data:
  - Pro-L 2: input grey or light blue, output dark blue, gain reduction red, loudness a thin line [R].
  - Pro-Q 4: sidechain spectrum outlined in light red, Spectrum Grab a white line, band collisions a red glow [R].
  - A "Use Accessible Colors" option exists [R].
  - Sound On Sound found Pro-Q 4 more sombre than Pro-Q 3 [R].
- The analyzer is interactive. It can show pre, post or external signal, with 60/90/120 dB range, resolution, speed, tilt (default 4.5 dB/oct) and freeze; Spectrum Grab lets you drag peaks directly [R]. Pro-C and Pro-L show scrolling level and gain-reduction histories [R].
- Modulation in Saturn and Twin is a live range indicator on the knob, starting at the current value and coloured by its source (yellow when sources mix) [R].
- Sizing: Mini to Extra Large plus a separate scaling percentage, and full screen with its own scale [R]. Compact modes hide the displays [R].
- The bundle stays consistent through an identical bottom bar, resize control, full-screen button and help structure [R].
- Sources:
  - https://www.fabfilter.com/help/pro-q/using/analyzer
  - https://fabfilter.com/help/pro-q/using/fullscreenandresize
  - https://www.fabfilter.com/help/pro-l/using/overview
  - https://www.fabfilter.com/help/pro-c/using/overview
  - https://www.fabfilter.com/help/saturn/using/modulationvisualization
  - https://www.soundonsound.com/reviews/fabfilter-pro-q-4
  - https://www.fabfilter.com/about

**Kilohearts (Phase Plant, snapins)**
- Modulation is colour-coded by type: control-rate orange, audio-rate green, modulation-of-modulation yellow [R].
- A modulated target changes colour. A small depth knob sits next to the source and shows on the target when hovered [R].
- Errors are drawn into the layout, for example a red arrow for a missing input [R].
- Snapins share one flat dark system with a coloured icon per snapin [I].
- Sources: https://kilohearts.com/docs/modulation · https://kilohearts.com/docs/phase_plant

**Cableguys (ShaperBox 3)**
- The drawn curve *is* the interface: no routing matrix, everything visible [R, founder interview].
- Sidechain and source waveforms can be overlaid on the curve. The pen snaps to the tempo grid [R].
- Scales 75–200 % [R]. Each shaper type has its own colour [I].
- Sources:
  - https://www.soundonsound.com/reviews/cableguys-shaperbox-3
  - https://www.musicradar.com/music-tech/fx/dg-wip-our-aim-with-shaperbox-is-to-make-it-easy-for-any-producer-to-get-complex-sounding-results-all-in-one-plugin-cableguys-talk-modulation-mad-multi-effects-plugins-and-more

**Baby Audio (Smooth Operator, Crystalline)**
- Colour is a user choice: Smooth Operator's background can be pink, green or blue, and Crystalline has light and dark modes [R].
- Smooth Operator's node curve sits over a live spectrum, with gain reduction hanging from the top while the spectrum rises from the bottom [R].
- Crystalline was praised for "the sparseness of its design" [R, SOS]. Its unconventional controls confused some users [R].
- Sources: https://babyaud.io/smooth-operator-plugin · https://www.soundonsound.com/reviews/baby-audio-crystalline · https://producerhive.com/buyer-guides/vst/baby-audio-crystalline-review/

**Soundtoys (Decapitator, EchoBoy, Little AlterBoy)**
- Hardware faceplates with a distinct colour per product [I/R]. Few, large controls [R].
- Resizing only arrived in v5.5, as size presets plus corner-drag. EchoBoy had been criticised as "poorly scaled" [R].
- Sources: https://support.soundtoys.com/article/125-how-do-i-resize-the-plug-in-gui · https://www.pluginboutique.com/products/1798

**Arturia (FX Collection)**
- Consistency of function and UI across the bundle is the praised quality [R, CDM].
- Hardware-modelled faceplates still "behave like software" [R].
- Hidden advanced panels and Standard/Advanced modes [R].
- Sources: https://cdm.link/review-arturia-fx-collection-5/ · https://musicradar.com/reviews/arturia-fx-collection-5-review

**Native Instruments (Massive X, Kontakt 8, NKS)**
- Modulation shows as coloured rings or lines next to controls; macros are red rings [R].
- Massive X was criticised for *missing* accent colours, which hurt readability [R, forum].
- NKS 2 lets plugins declare parameter colours [R].
- Sources: https://docs.native-instruments.com/online-guides/massive-x-manual/en/edit-view · https://www.native-instruments.com/de/blogs/blog/what-is-nks

**iZotope (Ozone, Neutron, Nectar)**
- The Ozone 6 redesign consulted a cognition specialist. The result: sparser layout, much larger digits, a friendlier palette [R].
- Assistant vs Detailed views [R]. Masking is shaded in orange [R].
- Corner-drag resizing since Ozone 9 [R].
- Sources: https://www.soundonsound.com/reviews/izotope-ozone-61-advanced · https://www.soundonsound.com/reviews/izotope-neutron-3-advanced

**Output (Portal, Thermal, Arcade)**
- Two-level UI: a performance view (X-Y pad, a few macros) and an Advanced view [R].
- One hero visual per product [R].
- Each macro has its own colour, repeated on the range arcs of every target it drives [R].
- Sources: https://www.soundonsound.com/reviews/output-thermal · https://musicradar.com/reviews/output-portal

**u-he (Diva, Zebra 3, Satin)**
- Scales 70–200 % in 10 % steps. A developer recommends a 20 px grid so steps land on whole pixels [R].
- Vector framework plus a culture of third-party skins; bitmap skins blur at odd zooms [R].
- In Zebra 3, modules only appear once added, and one spline editor serves both waveforms and MSEGs [R].
- Sources: https://u-he.com/products/diva/ · https://www.kvraudio.com/forum/viewtopic.php?p=8774627 · https://u-he.com/products/plug-ins/zebra3/

**Xfer (Serum 2, OTT)**
- A grey base lets the subtly coloured wavetables, envelopes and LFOs stand out [R].
- Modulation is a blue arc on the knob; dragging the LFO header onto a knob assigns it [R].
- Criticised as cramped in places [R].
- Source: https://www.soundonsound.com/reviews/xfer-records-serum

**Unfiltered Audio (BYOME, SpecOps)**
- Resizable, with light and dark modes across the line [R].
- Modules look uniform. Collapsing a module turns its knobs into sliders and shortens labels to one letter [R].
- Every module has its own meters [R]. The SpecOps visualiser has six modes but is CPU-heavy [R].
- Sources: https://www.unfilteredaudio.com/ · https://www.musicradar.com/reviews/unfiltered-audio-byome

**Polyverse (Supermodal, Gatekeeper)**
- Designer Scott Kane calls it "imaginary hardware": no decoration without function, for example tick marks you can click [R].
- Source: https://www.mixonline.com/the-wire/polyverse-gui-designer-scott-kane-on-the-visual-design-of-supermodal

**Minimal Audio (Current, Rift, Fuse)**
- Reviewers describe a "friendly, consistent" house style [R, CDM].
- Rift's central scope shows both distortion engines and the output [R].
- Fuse puts band nodes on the spectrum, with input and output spectrograms and per-band gain displays [R].
- Sources: https://www.soundonsound.com/reviews/minimal-audio-rift · https://www.musicradar.com/reviews/minimal-audio-fuse-compressor-review

**Sonnox (Oxford Dynamic EQ, Claro)**
- A recognisable "Oxford template" across products, with an always-on analyzer [R].
- Claro has three views of rising depth (Mix / Produce / Tweak) and a frequency heat map [R].
- Sources: https://www.soundonsound.com/reviews/sonnox-oxford-dynamic-eq · https://www.soundonsound.com/reviews/sonnox-claro

**Eventide (SP2016, Blackhole, Physion)**
- Hardware-faithful panels, each product looking different. It is the counter-example to a unified system [R].
- Sources: https://tapeop.com/reviews/gear/129/sp2016-reverb-plug-in · https://ask.audio/articles/review-eventide-blackhole-lost-in-space

**Tokyo Dawn Records (Nova, Kotelnikov)**
- Fixed UI scales (100/125/150 %) and a "no display" mode [R].
- Frame rate for meters and analyzers is a user setting; there is an experimental OpenGL renderer [R].
- The value text under a knob can itself be dragged [R].
- Sources: https://www.tokyodawn.net/tdr-nova/ · https://www.tokyodawn.net/tdr-kotelnikov/

**Goodhertz**
- One system for every plugin. The founder says there are no knobs in any of their plug-ins [R, SOS].
- Flat sliders with built-in peak meters [R].
- Shared modifier keys: Option-click resets, Shift is coarse, Cmd is fine [R].
- Dark mode follows the OS [R]. Plainness is the stated risk; a review called one plugin "plain-Jane" [R].
- Sources: https://www.soundonsound.com/reviews/goodhertz-plug-ins · https://goodhertz.com/vulf-comp/manual/?v=3.7

### 2.2 DAW-native suites

**Ableton Live (EQ Eight, Compressor, Roar, Meld)**
- The output spectrum sits behind the curves [R].
- Compressor has three views (Collapsed / Transfer Curve / Activity), with grey input and an orange gain-reduction trace [R].
- Spectral devices draw dry and wet in two hues [R].
- Roar's sections unfold, and its modulation matrix grows when you touch a control [R].
- Meld colours its two engines A and B [R].
- Sources: https://www.ableton.com/en/manual/live-audio-effect-reference/ · https://www.soundonsound.com/techniques/ableton-live-12-roar

**Bitwig Studio**
- Modulation colours: mono blue, poly green, with cyan markers for the current value. In routing mode, assigned targets brighten and the rest dim [R].
- Bitwig 6 uses a darker grey, gradient fills on clips and automation, and curved pencil segments [R].
- Port colours in the Grid encode signal type [R].
- Sources: https://www.bitwig.com/userguide/latest/the_unified_modulation_system/ · https://www.soundonsound.com/reviews/bitwig-studio-6

**Logic Pro**
- Channel EQ has a pre/post analyzer that can be turned off to save CPU [R].
- Pitch Correction uses an on-screen keyboard for the scale and a correction meter [R].
- Flex Pitch draws pitch deviation as bars against a zero line, with hotspots for drift and vibrato [R].
- Sources:
  - https://help.apple.com/logicpro-effects/mac/10.1/en.lproj/lgcef1edccd9.html
  - https://support.apple.com/guide/logicpro-ipad/lpipb66e0ba1/ipados
  - https://help.apple.com/logicpro/mac/10.2.1/en.lproj/lgcpc355ded2.html

**Pitch and curve editors**
- Graph-mode pitch editors draw detected pitch and corrected/target objects in two contrasting hues [R].
  - Source: https://www.antarestech.com/blog/understanding-graph-mode-in-auto-tune-pro-x
- Blob-style note objects encode pitch, length and loudness in one shape [R].
- Vital (GPLv3) animates every modulation source so you can see what it does, and requires OpenGL 3 [R].
  - Source: https://github.com/mtytel/vital
- Bitwig's curve editor pops out at any size and has a grid snap that can be toggled off [R].

### 2.3 Patterns across the field

1. **Analyzers sit inside the editor, beneath the editable objects.** Dim live data is drawn underneath bright curves and handles that you can grab.
2. **Measured and intended get two contrasting hues.** Examples: detected vs corrected pitch, dry vs wet, input vs gain reduction.
3. **Gain reduction is shown three ways:** an instantaneous meter, a scrolling history, and a transfer curve. The best tools offer all three.
4. **Modulation is drawn on the control** as an arc that starts at the current value, with a live marker. It is coloured by source or by type.
5. **Red means gain reduction, clipping or errors.** Spending it on decoration costs meaning.
6. **Progressive disclosure:** compact or collapsed, then standard, then advanced. Displays can be hidden.
7. **Resizing is table stakes.**
   - Size presets plus a separate scale (FabFilter).
   - 10 % steps on a 20 px grid (u-he).
   - Free vector resizing (iZotope, BYOME).
   - Fixed scales (TDR).
   - Bitmap UIs get criticised.
8. **Dark by default, with light mode common.** Identity comes from accent hue and layout, not from the background.
9. **Systems beat one-offs.** Goodhertz, Minimal Audio, the Sonnox template and FabFilter's chrome let users carry skills across products; Eventide is the counter-example. Consistency is a selling point that reviewers name.
10. **Direct manipulation:** drawn curves, grabbing the spectrum, drag-to-modulate.
11. **A flat look with physical affordances.** Pure flat reads as "plain"; full skeuomorphism reads as legacy. Leaders keep the affordances (arcs, handles, ticks) and drop the decoration.
12. **The best editors share one shape editor:** one spline/segment editor reused for LFO, MSEG and envelopes, with snapping and curved segments.

### 2.4 What D6 forbids us to take

These are the trade dress of the products above. None of the takes or the example theme uses them:

- FabFilter's specific multi-hue band palette and its floating band panel as a layout.
- ShaperBox's tab bar of coloured shaper types as a layout.
- Two-hue pitch-graph colour pairings copied from a specific product.
- Blob-shaped notes as a visual signature.
- Any product's hardware faceplate, knob artwork or brand names.

Features (a pre/post analyzer, band solo, a GR history, a drawn curve, a pitch graph) are fair game. The look is ours.

---

### 2.5 3die.fr (D59 reference; R17 goes deep)

Seen in a browser on 2026-12-07 (https://3die.fr/). It is Jorik's own "Design, Art & Technologies Label". It links to theageofdata.net and iori.me.

**What is on the landing page:**
- A full-screen real-time 3D scene: a chrome sphere reflecting a cloudy blue sky, white platonic solids and a torus floating around it, and a reflective water horizon.
- Huge lowercase rounded geometric sans nav words in bright yellow, right-aligned (web / start / shop / 3die / iori).
- A small yellow "the age of data" label at the top left.
- A stacked tri-chevron mark in green, blue and orange.
- A blur-to-sharp reveal on load.
- The `start` page is titled "GPU Flocking Birds", so live GPU generative graphics are part of the language (inferred from the title).

**Why it works:**
- The UI layer is minimal: a few words, one colour.
- All richness lives in a live rendered world behind it.
- One loud signal colour (yellow) against a deep natural blue.
- Scale contrast: giant nav words against a tiny label.
- Material realism (chrome, reflection) instead of drawn decoration.

**What a 3DAW theme would need to go there:**
1. A **backdrop layer**: a live GPU scene or shader behind transparent panels.
2. **Panels that can be transparent or outline-only** over that backdrop.
3. **Custom display fonts** and very large type outside the D35 ramp.
4. **Per-theme icon and glyph sets.**
5. **Reflective or chrome materials**: an environment-mapped gradient on knobs and frames.
6. **Theme-owned accent families.**
7. Possibly a **load reveal**, which is animation and needs its own decision under D36.

These are listed as format capabilities in §5.3 so R17 can design against them. No assets were copied. Whether we may reuse 3die assets inside 3DAW is Jorik's call, since it is his label (§9).

---

## 3. Principles

### 3.1 What makes the tools one family

1. **One chrome.** Every device has the same frame, header, display well, grid, label style and value style. These are tokens and theme shapes (§5), so ZON panels (D53) get them for free.
2. **One glyph system.** Each tool has a 12×12 line glyph drawn with the same stroke on the same grid, shown in every board:
   - EQ: a bell
   - Compressor: a knee
   - Limiter: a ceiling
   - Multiband: steps
   - Delay: decaying dots
   - Saturator: a tanh curve
   - Tune: a snap staircase
   - Shaper: a saw
   - Goodizer: a star

   The glyph is the tool's ident in the rack, ⌘K, the browser and MCP screenshots. Themes may swap the glyph set as a whole, never per tool.
3. **One control grammar.**
   - Controls: bar, knob, chip, segmented control, readout, meter.
   - States: rest, hover, pressed, focus, modulated, bipolar, disabled (D57).
   - Gestures: vertical drag, Shift for fine, double-click to type, Option-click to reset (A4).
   - Modulation is drawn the same way everywhere (D52).
   - Themes change how a control looks (§5.2 `control`), not how it behaves.
4. **One data language.** These are the same widget in every tool:
   - the GR history, the analyzer and the curve/shape editor (shaper = LFO = D31 curve segments);
   - the pitch graph.
5. **One hue rule.**
   - Chrome is neutral. Tool neon goes on data and set values only.
   - Semantic colours keep their meaning everywhere: `accent` for selection, `focus.ring`, `modulation`, `automation`, `state.record`, `state.warn`.

### 3.2 "Data + neon + brutal" without noise

- **The neon budget per panel** is one tool neon plus the semantic colours. Displays may add the frequency ramp or pitch-class colours as data colour modes (§4.4).
- **Brightness ladder:** grid < analyzer < individual band contributions < summed result < handles < the focused or selected object. Neon lines sit on a near-black or black well so they reach 6–21:1 contrast (§8).
- **Brutal is structural:**
  - hairlines instead of fills to separate areas;
  - square or chamfered corners;
  - ticks and rules as scales;
  - visible grids;
  - mono numbers in fixed columns;
  - no shadows, no bevels, no fake depth.
- **Sci-fi is framing, not ornament.** Frames, brackets, codes and LED segments carry information: identity, scale, address, level. Anything purely decorative belongs in a theme, not in the base.
- **Glow belongs to light-emitting data only:** the result curve, the GR trace, corrected pitch and the status dot. It never goes on text, chrome or controls other than value arcs.

### 3.3 Per-tool neon on a shared base

- The base stays `design/tokens.json` (Studio Dark / Light), plus the device tokens in §5.
- Each tool has an `a` (its neon) and a `b` (a dim or counter colour), plus derived values: `on.a` (black or white by luminance), the soft fill (22 %) and the glow (55 %).
- Users retint a tool, or switch the whole rack to one neon, through D29.
- Families (§5.2) let a theme assign all tool hues from one named set.

### 3.4 Live data on a GPU (within D36)

These carry over from revision 1:

- **Data moves; chrome never tweens.** Smoothing is DSP: analyzer ballistics and peak-hold falloff are tokens.
- **Lines:** 1.5–2.5 px AA polylines with no join artefacts.
- **Fills:** gradient fills fade to nothing.
- **Analyzer:** about 1/24-octave bins with tilt, post bright, pre as a ghost.
- **GR:** gain reduction hangs from the top beside the level history, with a dashed threshold.
- **Pitch:**
  - detected pitch is muted and corrected pitch is bright;
  - target notes are capsules with pull lines.
- **Shaper/LFO:** a filled curve over the shaped audio, with a playhead plus a live-value dot.
- **Frame rate:** analyzers run at display rate by default; `analyzer.fps` caps it.

---

## 4. Three looks on the D58 base (rev 3)

Each look varies the big things. The table is the at-a-glance difference:

| | **A · Terminal** | **B · Field** | **C · Console** |
|---|---|---|---|
| **Density / grid** | Ultra-dense: 10 px rows, 6–8 px dot grid, every pixel used | Airy: 40–60 px margins, few elements, huge gaps | Medium: modules on a 16 px chamfer grid |
| **Panel shape** | Raw 1 px hairline boxes, titles inset into the top edge, no fills | **Borderless.** Rounded solid colour cards (22–28 px radius) that float; the rest has no boxes at all | Heavy chamfered frames: 3 px outer neon rim, inner rim, notch tab, screws |
| **Colour use** | Monochrome greys plus **one** acid neon (`#c6ff00`); red only for record and threshold | **Full-bleed neon fields** per tool (EQ cyan, comp orange, Tune magenta, shaper yellow); ink is black on the field | **Per-tool neon** on dark navy plates; glow on light-emitting parts only |
| **Type** | 9–10 px Menlo-style mono, caps, tables | 13–110 px heavy geometric sans, lowercase names, giant numbers | DIN-style condensed caps with tracking, plus 7-segment numerals |
| **Controls** | **Numeric drag fields** `LABEL [ −18.0 dB ]` with a 1 px value rule; the focused field is inverted; tables (bands, notes, points) are editable rows | **Fat sliders** (14 px track, 22 px thumb), pill chips, big tappable numbers | **Big dials** (r 26–38) with a 30-tick lit ring and a glowing value arc; chamfered keys |
| **Data drawing** | 1 px lines, raw bins, number columns, 1 px min/max waveforms | **Filled terrain**: solid black spectra, GR hanging as a white mass, waveforms as solid mirrored mountains, the shaper as a black silhouette | **LED cells and dots**: spectrum and GR as cell matrices, waveforms as dot columns, curves as glowing dotted lines, 7-segment readouts |
| **Linked clips** | `[A1] kick_01` label in neon with a neon clip outline | A white numbered badge (A, B, C) on the clip | A neon chain tab `⛓A` on the clip corner, with a brighter outline |
| **Playlists / takes** | `PL 2/3` column in the track row | "take 2/3" under the name, plus a tinted underline lane | `PL 2/3` on the track plate |
| **Detached window** | Neon-titled hairline window (Shaper) with `⇲ DOCK ✕` | Floating card with a deep drop shadow (Tune) | Framed module with a neon halo (Tune) |
| **Feels like** | A trading or terminal console; Ikeda-like data | A poster or a phone instrument app; colour you can see from across the room | A spaceship console or a modular rack |

### 4.1 A · Terminal

**Workspace.** The top bar is one text row: `3DAW │ ▶ PLAY ■ STOP ● REC │ POS 033.2.4.120 BPM 124.000 …`, with ⌘K at the end.

The browser is a tree list with an inverted selection row. Arrangement rows are text:

```
01 KICK · · · -6.0 1/1
```

Linked clips have neon outlines. The rack shows summaries as small plots plus number tables.

**EQ editor:**

- A large hairline response plot with a dot grid.
- The pre-EQ spectrum as a dark line and the post-EQ spectrum as a grey line; the EQ sum in neon.
- Square band handles. The selected band draws a vertical rule with its values.
- A **band table** with sortable rows; the selected row is inverted.
- Drag fields for the selected band.
- A peak-bin number column with ASCII bars.

**Compressor:** transfer plot, a 6 s history drawn as 1 px input/output columns with the GR trace and the threshold rule, a parameter field list, and a GR readout with a 40-cell bar.

**Tune:** a dense pitch grid with outlined notes labelled `A4 −35¢`, a grey raw line and a neon corrected line, a note table, and correction fields.

**Shaper:** a 1/32 grid, a neon curve with square points over a dim waveform, and a **point table** (x, y, bend, shape).

**Strengths:**

- Maximum information, keyboard-first.
- MCP and screen readers map one-to-one onto tables.
- The cheapest look to render.

**Risks:**

- Intimidating to new users.
- Mono at 10 px needs crisp pixel-snapped text.
- Little hierarchy beyond the single neon.

### 4.2 B · Field

**Workspace:**

- A big **"3daw"** wordmark and round transport buttons.
- Position in 44 px type and tempo in 44 px type.
- A white ⌘K pill.
- A plain-text browser with no box.
- Each track is a tall colour band of terrain waveforms with the track name in 22 px heavy type.
- Rack summaries are colour cards: an EQ card in cyan and a compressor card in orange, each with one giant number.
- Tune is detached as a floating magenta card.

**EQ editor:**

- The whole area is a cyan field.
- The spectrum is solid black terrain with a translucent pre-EQ ghost behind it.
- The EQ sum is a 6 px white line; band handles are black discs, with the selected one white.
- On the right: **380 Hz / −4.5 dB at 96 px**, sliders for Q, output and mix, and filter-type pills.

**Compressor:**

- An orange field: input terrain at 25 %, output terrain in black, gain reduction as a white mass hanging from the top, and a black threshold bar.
- A **−6.2 dB** readout at 110 px.
- Ratio shown both as a filled transfer shape and as "4 : 1" in big type.

**Tune:** a magenta field with black pill notes (the selected one white), a white corrected line over a faint raw line, "A4" at 110 px, and round key buttons.

**Shaper:** a yellow field, the curve as a solid black silhouette with the waveform showing through, round points, and "80%" with "1 bar" in big type.

**Strengths:**

- The most recognisable and the most "colourful".
- Touch-friendly.
- Every tool is a colour.
- Big numbers read from across the room.

**Risks:**

- Lowest density. A rack of ten devices cannot use full fields, so the rack keeps cards and the editor areas carry the fields.
- Full-bleed colour fights the D26 "flat dense panels" default.
- Needs a light-theme story: invert to ink on a pale field?

### 4.3 C · Console

**Workspace:**

- A framed top console holding chamfered transport keys, **7-segment** position and tempo, a CPU LED bar and a framed ⌘K key.
- Framed browser buttons.
- An arrangement where every track has a plate with a colour spine, waveforms are **dot columns**, and linked clips carry chain tabs.
- Rack modules: EQ with an LED-cell spectrum, a dotted curve and two dials; compressor with a GR cell stack and a 7-segment readout.
- A detached Tune module with a magenta halo.

**EQ editor:**

- A 96×30 LED-cell spectrum with red clip cells at the top.
- A white dotted EQ curve and diamond band handles.
- Six **big dials** with lit tick rings; the focused one has a dashed ring.
- A 7-segment band number.

**Compressor:**

- The transfer curve as cells plus a dotted line.
- History as a cell matrix: input and output in white, GR cells in orange from the top.
- A 7-segment GR readout, IN, OUT and GR LED columns, and seven dials.

**Tune:** the piano roll is a cell grid. Notes are lit cell rows, with the selected one white. Detected pitch shows as faint dots and corrected pitch as a lime dotted line. Below: dials, "A4" in the display face and a 7-segment cents readout.

**Shaper:** a cell-column step view under a white dotted curve, glowing points, lane keys, and dials.

**Strengths:**

- The strongest "sci-fi instrument" reading.
- Each tool is identifiable by its neon.
- Hardware-like controls are familiar to producers.

**Risks:**

- The most chrome: frames, screws, rims.
- The heaviest look to draw (cells and glow).
- Dials are less precise than fields; keep drag-number entry under every dial (A4).

### 4.4 Shipping fonts (render stand-ins → OFL candidates)

| look | render font (macOS) | ship candidate | licence |
|---|---|---|---|
| Terminal | Menlo / SF Mono | JetBrains Mono, Space Mono, Martian Mono | OFL 1.1 |
| Field | Avenir Next Heavy / Condensed | Unbounded, Archivo (wdth/wght VF), Nunito Black | OFL 1.1 |
| Console | DIN Alternate / Condensed | Chakra Petch, Oxanium, Tektur, Big Shoulders; 7-segment as our own glyph set | OFL 1.1 |

None of the render fonts are bundled.

Font licences were checked in R17:

- **Reserved Font Names:** some candidates' licences reserve the font name, so those fonts must ship unmodified.
- **Proprietary:** Monument Extended and Eurostile are proprietary and excluded.

### 4.5 What the looks add to the theme format and the renderer

Revision 2's theme format (§5) handled colour, shape, frame, material and control *style*. The three looks show that a theme must also own the following.

| need | why | format key (proposal) | renderer |
|---|---|---|---|
| **Density scale** | Terminal at 10 px rows vs Field at 60 px gutters | `density: { unit, row, gutter, margin }`, applied by the layout kit (D55) | none (layout) |
| **Control form per parameter class** | Field vs slider vs dial for the same parameter | `control.form: { continuous: "field" \| "slider" \| "dial", enum: "table" \| "pills" \| "keys" }` | widgets already exist as kinds; add a "field" widget with value rule and inverted focus |
| **Data-drawing style per data type** | Lines vs terrain vs cells | `viz.style: { spectrum, waveform, gr, pitch, curve }` set to `line \| terrain \| cells \| dots` | `plot` gets fill-to-floor and fill-from-top (terrain) plus a cell mode (quantised in the fragment shader) |
| **Type ramp beyond D35** | Giant readouts (Field 56–110 px), 7-segment numerals (Console) | `type.ramp: { … display: [56, 96, 110] }`, `type.numerals: "font" \| "seg7"` | more atlas faces (or MSDF for very large sizes); seg7 drawn as rect instances (7 per digit) |
| **Area/editor chrome** | Header styles differ per look (text row / big title / framed tab) | `area.header.style` | none |
| **Card / field surfaces** | Field look's full-bleed tool colour | `surface.tool: "field" \| "panel"`, ink colour derived per tool (`tool.*.on`) | rounded rect exists |
| **Floating windows** | Detached editors (Jorik: panels float and detach) | `window.float: { shadow, halo, titlebar }` | outer glow / shadow (alpha-0 additive trick for halos; a blurred shadow needs a small blur or a pre-baked SDF falloff) |
| **Linked-clip and playlist marks** | Each look marks them differently | `clip.link.style: "label" \| "badge" \| "tab"`, `track.playlist.style` | none |

Rough GPU cost for the heaviest view (the Console EQ editor):

- **Cells:** 96×30 = 2,880 instances, or one plot quad in cell mode.
- **Dials:** 6 dials × (31 ticks + 4) ≈ 210 instances.
- **Text and frames:** about 300 instances.

That is under 0.3 ms with the cell mode and about 0.4 ms drawing cells as instances, against R4's ≤ 4 ms budget. Field's terrain fills are one plot each. Terminal is the cheapest.

### 4.6 Recommendation (for the grill, not decided)

- Ship **one** look as the default and the others as built-in themes.
- **Terminal** fits D58 "as minimal and brutal as possible" best and is the cheapest to engineer first, so build the widgets against it.
- Make sure the format supports Field's density, terrain and type scale and Console's frames, cells and dials from day one. Then the other two are theme files, not forks.

A plausible combination:

- **Terminal** for arrangement and mixer.
- **Console-style** dials in the full editor areas.

Mixed looks per area are what D59's qualifiers allow. This is Jorik's call (§9).

### 4.7 Superseded

- **Revision 2's takes** (Raw / Signal / Instrument) differed only in details: bars vs rings, mono vs Inter, glow, chamfer size. They are retired.
- **Revision 1's directions** (Lumen / Prism / Overprint) are retired. Two ideas survive:
  - Prism's **frequency-coloured data** becomes a `viz` colour mode in any look.
  - Overprint's **ink overlaps** become a theme example.

---

## 5. Theme system (D59)

### 5.1 What a theme can change, and what it cannot

| a theme **can** change | a theme **cannot** change |
|---|---|
| every colour token (D29), per theme variant (dark/light) | layout topology, sizes of hit targets (`size.hit.*`), area structure (that is a *workspace preset*, D60) |
| per-tool palettes, and families that assign them | element ids, the MCP tree, the keyboard map (D13) |
| shape per element class: corner kind and size **per corner**, notch, stroke width/colour/dash, inset | semantic meaning: selection, focus, modulation, record, warning stay recognisable (checks in §5.4) |
| frames: brackets, ticks/rulers, header tab shape, codes, rules | behaviour: gestures, value mapping, ranges |
| materials (procedural): flat, gradient, scanlines, dots, grid, noise, "chrome" env-gradient | timing: D36 still holds; any animated material needs its own decision |
| control styles: knob `ring`/`dial`/`wedge`/`disc`, bar `fill`/`outline`, meter `bar`/`led`, handle `ring`/`square`/`diamond`/`disc` | arbitrary code: themes are data only, with no shaders or scripts in v1 |
| type: family per role (UI, value, display), sizes beyond D35 for readouts/display, case, tracking | |
| data drawing: line width, glow, fill, analyzer style, data colour mode, blend mode | |
| glyph and icon set (whole set) | |
| backdrop (§5.3, needs a decision) | |

### 5.2 File format (proposal)

A theme is a JSON file with the same shape as `design/tokens.json` (D23/D29), so `palette.html` and the app load it the same way.

- `extends` stacks themes: `base:raw` ← `instrument` ← `user-tweaks`.
- Keys are **element classes**: `panel`, `device`, `display`, `control`, `control.knob`, `control.bar`, `chip`, `header`, `meter`, `handle.band`, `area`, `area.header`, `overlay`, `track.header`, `clip`. Optional qualifiers narrow a key to one tool or area editor, for example `device[eq]` or `area[arrangement]`.
- Values are tokens or literal values.
- Whether the file is JSON or ZON (D53 panels are ZON) is an open question (§9). JSON keeps D23's single token file.

```jsonc
{
  "$theme": { "name": "Instrument", "extends": "base:raw", "version": 1, "variants": ["dark", "light"] },
  "color":   { "device.body": "#0d1013", "display.well": "#04070a", "device.line": "#26303a" },   // per variant via "themes.dark.color" as today
  "tool":    { "eq": { "a": "#2ee6ff", "b": "#0f5f6e" }, "...": {} },
  "family":  { "use": "neon", "sets": { "neon": ["#2ee6ff", "#b6ff3b", "#9b7bff", "#ff7a2e", "#ff3b6b", "#2bffb0", "#ff4dff", "#ffe14d", "#ffffff"] } },
  "shape": {
    "panel":   { "corner": "chamfer", "size": 9, "stroke": { "width": 1, "color": "device.line" } },
    "display": { "corner": "chamfer", "size": 3, "stroke": { "width": 1 } },
    "control": { "corner": "chamfer", "size": 3 },
    "device[limit]": { "corner": ["chamfer", "square", "chamfer", "square"], "size": [12, 0, 12, 0] }   // per-corner TL TR BR BL
  },
  "frame":    { "device": { "brackets": { "length": 9, "color": "tool.a" }, "foot": { "ticks": 6, "major": 5 } },
                "header": { "shape": "tab.slant", "code": true, "rule": "dots" } },
  "material": { "device.body": { "kind": "scan", "pitch": 3, "alpha": 0.028 } },
  "control":  { "knob": { "style": "dial", "ticks": 21 }, "bar": { "style": "outline", "cursor": 2, "ticks": 10 },
                "meter": { "style": "led", "segment": 3, "gap": 1 }, "handle.band": "diamond" },
  "type":     { "ui": "Inter", "value": "JetBrains Mono", "label": { "case": "upper", "tracking": 1.2 }, "readout.size": 20 },
  "viz":      { "glow": 0, "curve.width": 2, "fill.top": 0.28, "analyzer": "line", "dataColour": "tool", "blend": "over" },
  "glyphs":   "builtin:line12"
}
```

`R14-themes.html` shows a complete exploratory theme file (`Workdesk`) and the panels it produces.

**Bundles and families** (Jorik: "like the bundles"):
- A theme may define several families and map tools to them, for example "dynamics" (comp, limit, multi) in hot colours and "spectral" (EQ, Tune) in cold colours.
- A family can also own frame and material, so a group of tools looks like a product line while still sharing the base grammar.

### 5.3 Capabilities an extreme theme (3die-style, R17) will need

These are not in v1 unless Jorik says so. The format reserves the keys now.

| capability | format key | renderer need | note |
|---|---|---|---|
| Live **backdrop** behind the UI (GPU scene, shader, image) | `backdrop: { kind: "image" \| "shader:<id>" \| "scene:<id>" }` | an offscreen pass before the UI pass; panels can be transparent | built-in shader ids only, or user WGSL as an opt-in (security/perf, §9) |
| **Transparent / outline-only panels** over a backdrop | `color.device.body` with alpha; `shape.panel.fill: none` | already supported (premultiplied alpha) | readability check: text ≥ 4.5:1 against a blurred backdrop sample |
| **Blur behind panels** (glass over a backdrop) | `material: { kind: "glass", blur: 12 }` | dual-Kawase blur of the backdrop texture, about 0.2–0.4 ms at 2× for full screen, once per frame | D26 limits glass to overlays: needs a decision |
| **Custom fonts** and display sizes | `type.ui/value/display: "<font file>"`, `type.display.size` | load OTF/TTF at runtime into the atlas, or MSDF | licence check per font (OFL fine) |
| **Icon and glyph sets** | `glyphs: "<set>"` | SDF or MSDF icon atlas per set | |
| **Chrome / reflective materials** | `material: { kind: "env", map: "<gradient or image>" }` | env-gradient lookup by surface normal on discs and frames (fake sphere normal from the SDF) | static, so no D36 issue |
| **Images** (panel art, textures) | `material: { kind: "image", src, fit, tint }` | texture array + atlas; memory budget | assets ship inside a theme package (zip) |
| **Free shapes** (non-rect panels, cut-outs) | `shape.<class>.path` (SVG-like path, limited) | path → SDF texture per shape, baked at theme load | keeps hit areas rectangular |
| **Load / reveal motion** | `motion.*` | | D36: each animation needs its own decision |

### 5.4 Guard rails (checks run on every theme)

- Text: at least 4.5:1 against what it sits on. Data neon: at least 3:1 against `display.well`.
- `accent`, `focus.ring`, `modulation`, `automation`, `state.record` and `state.warn` stay at least 20 ΔE76 from every tool colour and from each other. Tool colours stay at least 25 ΔE76 apart, and families are checked as sets.
- Focus rings are never hidden: a theme may restyle them but not remove them (D57).
- Hit targets are never smaller than `size.hit.target`.
- A failing theme still loads. It gets warnings in the theme editor and over MCP (`theme.check`).

### 5.5 Theme workflow ("using some workflow")

1. **Live editing.** A theme editor area (D27 editor type "Theme") lists element classes with live preview. Every key is also an MCP tool (`theme.set`, `theme.check`, `theme.export`), so Claude can build a theme end-to-end (D13).
2. **Hot reload** from disk, as ZON panels already do (D53).
3. **Theme packages:** a folder or zip holding `theme.json` plus optional fonts, images and a preview. Licence fields are kept, as with sounds (D34).
4. **Stacking:** base → built-in theme → user overrides. Per-area overrides allow, for example, a sci-fi mixer with a Terminal arrangement.

---
## 6. Renderer needs (Dawn, instanced quads, SDF, glyph atlas)

### 6.1 Today

`src/ui/draw.zig`, `src/ui/ui.wgsl` and `src/ui/gpu.zig` provide:

- 64-byte instances: rect, uv, clip, colour, kind, radius, extra.
- One pipeline, drawn with one instanced draw call.
- Instance kinds: rounded-rect SDF, glyph (R8 atlas), the D49 audio-body kinds that read storage buffers and a 256×N ramp texture, and a triangle.
- Premultiplied blending (`One, OneMinusSrcAlpha`).
- No MSAA (`sampleCount = 1`); AA comes from the SDF.

Shaper and fade curves are currently stacks of 1–1.5 px rects (`shaper_ui.zig:163`, `:329`). That steps on steep segments and cannot glow or fill with a gradient.

### 6.2 What the base, the takes and the theme system need

| need | for | approach | rough cost |
|---|---|---|---|
| **AA polylines** with line, fill-to-floor, dash and glow modes | all curves: EQ, transfer, GR, pitch, shaper, LFO, automation (D31) | new `Kind.plot`: one quad per curve. The fragment reads samples from a storage buffer (like `audioBody`) and takes the distance to the nearest 2–4 segments. Gives coverage, a gradient fill below the line, and glow as `exp(−d²/σ²)` written **with alpha 0**, which is purely additive under our blend: no blur pass and no new pipeline. | 1 instance per curve. A 600×250 pt plot at 2× is about 600 k px × ~6 segment tests. Nine overlapping curves come to roughly 0.05 ms on M-series. Upload is 2 KB per 512-sample curve per changed frame. |
| **Rect SDF v2: per-corner shape** (round, chamfer, square, notch) and **size**, **stroke-only** with width, dash | §5 shape, all takes | Pack 4 corner kinds (2 bits each) and 4 sizes (u8 each) into the instance. The `uv` field is unused by rects (16 bytes free). Chamfer: replace the corner circle with a 45° plane, `d = (q.x + q.y − k)/√2`. Stroke: `abs(d) − w/2`. | No new instances. A few ALU ops more per pixel. |
| **Gradients and materials** on rects: 2-colour linear, scanlines, dot grid, noise, env-gradient | Instrument, themes | Material id plus parameters, in `uv`/`extra` bits; procedural in the fragment shader. A second colour goes into `uv` as a bitcast u32. | 0 textures. Under 5 % extra fragment cost on affected rects. |
| **Outer glow on rects** (status dots, theme frames) | Signal, themes | The same additive alpha-0 trick, using the SDF distance outside the shape. The instance rect is grown by the glow radius. | Fill-rate only. |
| **Arc, ring, pie and tick scales** | ring and dial knobs, wedge (themes), round meters | New `Kind.arc`: annulus or pie SDF clipped to [a0, a1], with butt or round caps. Ticks are tiny rect instances, or a tick mode in the arc kind (repeat by angle). | 1–3 instances per knob. |
| **LED meters, ruler ticks, brackets** | Instrument, themes | A "frame builder" on the CPU emits plain rects and segments from theme frame params. | About 30–60 instances per device frame. |
| **Hairlines that stay crisp** at UI zoom 75–200 % (D35) | Terminal | Snap strokes to device pixels after the zoom transform; draw a 1-physical-px stroke as `stroke = 1/scale` points. | 0. |
| **Ramp and pitch-class lookups** | data colour modes (§4.4) | Already exists: the ramp texture. Add a 12-entry pitch-class uniform. | 0. |
| **Blend modes** (multiply, screen) | Overprint-style themes only | WebGPU blend state is per pipeline, so we need 2 extra pipelines. Multiply: `src=Dst, dst=OneMinusSrcAlpha`. Screen: `src=One, dst=OneMinusSrc`. The emitter tags runs; the encoder switches pipeline per run. | A few extra draw calls, and only when a theme uses them. |
| **Fonts:** mono caps faces, display sizes, theme fonts | Terminal (mono everywhere), Field (display sizes), themes | Add atlas faces (`draw.Face`). Theme fonts are loaded at theme load. MSDF only if readouts must zoom smoothly. HarfBuzz/FreeType replaces stb for production text (R4). | About 10–40 KB of atlas per face per scale. |
| **Backdrop, glass, images, free shapes** | extreme themes (§5.3) | An offscreen backdrop pass, dual-Kawase blur, a texture array, and path→SDF baking. | Backdrop pass: depends on the shader. Blur about 0.2–0.4 ms full-screen at 2×. Defer until R17 or Jorik decide. |

### 6.3 Budget

An expanded Instrument-take EQ (frame, header, analyzer, 6 band plots, the sum with glow, the dynamic plot, 6 handles, 6 dial knobs with ticks, about 150 glyphs) comes to **about 350 instances**. Even with all plot fragment work, that is **well under 0.3 ms of GPU time** against R4's ≤ 4 ms whole-UI budget per frame at 120 Hz.

A Terminal rack of 10 devices costs about the same as today's grey panels plus 10 plots.

### 6.4 Data path

The audio thread pushes frames into lock-free per-device rings. FFT and ballistics run on an analysis thread. The UI copies the latest frame into plot buffers only when it changed (the D49 pattern).

### 6.5 Order of work

1. `Kind.plot`
2. Rect SDF v2 (per-corner chamfer, stroke)
3. `Kind.arc`
4. Gradients and procedural materials
5. Frame builder
6. Theme loader for the §5.2 keys, with checks
7. Mono and display atlas faces
8. Later, if needed: blend pipelines, then backdrop, blur and textures (R17).

---

## 7. Workspace presets (D60)

Presets are D27 area layouts: an area tree, an editor type per area, and default sizes. They are data, separate from themes. A theme restyles; a preset rearranges. They combine freely.

### 7.1 Live-style: the engineering baseline

Match it as closely as possible (D44/D60):

- **Top:** control bar with transport, tempo, metre, loop, CPU and MIDI/key map.
- **Left:** browser (collapsible).
- **Centre:** main area that toggles between Arrangement and Session.
- **Bottom:** detail view that toggles between the device chain and the clip editor (piano roll / sample editor).
- **Bottom-left:** an info view.
- **Mixer:** in Session, mixer strips sit under the clip grid. In Arrangement, the mixer is an optional strip at the right of the track headers.

This layout is the fixture for every UI test and MCP screenshot (R8). Device panels (R15/R16) are designed at 172 px height in the detail view first, then expanded as D27 area editors.

### 7.2 Pattern-style (FL Studio-like topology)

- A pattern/step-sequencer area (channel rack) and a playlist area.
- A piano roll and a mixer, usually floating or tabbed.
- A browser on the left.
- Workflow: patterns are arranged as blocks on the playlist.
- Our model needs a "pattern" clip type or a view over clips that maps onto it. This is a product question, not only a layout question (§9).

### 7.3 Edit/Mix-style (Pro Tools-like topology)

- **Edit window:** tracks with inline columns (I/O, inserts, sends, comments) in the track header, plus a clip list on the right.
- **Mix window:** a full-screen console with inserts, sends and I/O per strip.
- Toggled with one key.
- Our areas: an arrangement area with extended track-header columns, plus a mixer workspace tab.

### 7.4 D6 for presets

- Only topology and workflow are copied.
- No product names, logos, iconography, colours or artwork appear in the UI.
- Preset names are an open question (§9). Options:
  - neutral descriptive names: "Arrange + Session", "Patterns + Playlist", "Edit + Mix";
  - or nominative "…-style" names in docs only.

---

## 8. Colour checks (computed in this repo)

ΔE76 against the Studio semantic colours, and contrast against the display well.

**Dark theme** (well `#000000`):
- All tool neons reach **6.1–21:1**.
- Collisions:
  - **eq cyan ↔ `modulation` 14.8** (fails the 20 ΔE rule);
  - **shaper yellow ↔ `state.warn` 13.1** (fails);
  - **limit ↔ `automation` 18.4** (borderline).
- Closest tool pair: comp ↔ shaper, 44.3 (fine).

**Light theme** (white well):
- Tool colours reach **3.7–18.9:1**.
- Collisions:
  - limit ↔ automation 12.5 (fails);
  - eq ↔ modulation 19.8 (borderline).

**Options:**
- Under D58 the semantic colours may themselves become neons. For example, `modulation` could move from `#4cc2d6` to a blue-violet or to white-dashed so EQ can keep cyan.
- Or retint EQ, shaper and limiter.

This is listed for the grill (§9).

**Accessibility:**
- Never rely on hue alone: band numbers, note names, module codes and GR sign are always printed.
- Ship a colour-blind-safe family as a built-in theme.

---

## 9. Open questions for Jorik (grill round)

1. ~~**Base take.**~~ Superseded by Q18 (revision 3 looks).
2. **Glow.** Allowed in the base, as a token defaulting to off, or theme-only? It is static, not animation.
3. **Type per look.** Is mono-everywhere (Terminal) acceptable as a default, given D35's "11 px Inter"? Should heavy display sizes (Field) and DIN-like condensed caps (Console) be theme-only?
4. **Semantic colours under neon.** EQ cyan collides with `modulation`, shaper yellow with `state.warn`, limiter with `automation`. Retint the tools, or move the semantic colours (for example, modulation to blue-violet)?
5. **Selection colour inside devices.** Does the orange `accent` stay, or does selection become white/outline in the brutal base?
6. ~~**Knobs vs bars.**~~ Superseded by Q20 (control form per look).
7. ~~**Where the powerful UI lives.**~~ Answered by Jorik on 2026-12-07: full resizable editor areas, with a compact summary in the rack (see Q22).
8. **Data colour modes.** Should frequency colouring (EQ, analyzer) and pitch-class colouring (Tune, possibly the piano roll D30) be defaults or options?
9. **Theme file format.** JSON extending `tokens.json` (D23/D29), or ZON like panels (D53)?
10. **Extreme-theme capabilities** (§5.3). Which belong in v1 of the theme system: backdrop scenes/shaders, glass blur over a backdrop (D26 currently limits glass to overlays), custom fonts, image textures, free shapes? May themes ship user WGSL shaders (power vs security/perf)?
11. **3die assets.** 3die.fr is Jorik's own label. May 3DAW ship 3die assets (fonts, the chevron mark, 3D scenes) in a built-in theme, and under what licence, given the project is AGPL with an MIT SDK?
12. **Preset names (D60).** Neutral names ("Arrange + Session", "Patterns + Playlist", "Edit + Mix"), or "Live-style / FL-style / Pro Tools-style" in docs only, never in the UI (trademarks, D6)?
13. **Pattern-style workflow.** Does the FL-like preset need a real pattern clip type (product scope), or only a layout over existing clips?
14. **Families.** Should built-in tools be grouped into families (dynamics, spectral, time, pitch) with family-level colour and frame, or does every tool get its own neon?
15. **Analyzer defaults.** On or off? Pre+post or post only? Display rate or capped?
16. **Resizing.** Device editors scale only with UI/area zoom, or also get size presets?
17. **Native plugins (D41).** May native plugins declare a tool neon and use theme control styles (identity as a public SDK style)?
18. **Which look is the default:** Terminal, Field or Console? Should the other two ship as built-in themes?
19. **Mixed looks per area:** may areas use different looks, for example Terminal for arrangement and mixer and Console dials in editor areas, or must one look rule the whole window?
20. **Control form:** should every continuous parameter show a typed drag field in all looks, with dials and sliders as an extra layer, or may a look use dials only?
21. **Field look light theme:** ink on a pale field, or no light variant?
22. **Rack vs editor area:** in Field and Console the rack shows summaries only. Should a double-click open the full editor area (Terminal shows this hint), or does the rack also expand in place?

---

## 10. Hand-over

### For R15 (EQ / comp / limiter / multiband) and R16 (Tune / shaper)

- Build panels only from tokens and element classes:
  - `tool.<id>.a/b`, `device.*`, `display.*`, `control.*`, `viz.*`;
  - control styles via `control.knob/bar/meter`.

  Then Terminal, Field, Console and any theme are data swaps, apart from control form and density, which the layout kit and widgets read from the theme (§4.5).
- Prerequisites: `Kind.plot`, rect SDF v2 and `Kind.arc` (§6.5 items 1–3). Do not draw curves with stacked rects.
- The GR history, analyzer, curve editor and pitch graph are each one shared widget.
- Jorik chose full resizable editor areas for the powerful UIs, with a compact summary in the rack. Design the editor area first, then derive the rack summary. Editors must work docked, split and detached (floating window).

### For R17 (experimental 3die / sci-fi theme)

- Design against the §5.2 format. Use the §5.3 capability table for anything beyond it, naming which keys you need.
- `R14-themes.html` and `design/concepts/src/board.js` are a working sandbox: add a theme object in `build.py`, run `python3 design/concepts/src/build.py`, and see the same EQ and compressor in it.
- The guard rails (§5.4) apply to every theme, even extreme ones.
