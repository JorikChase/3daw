# R18 — Ableton Live 12: layout architecture, design palette, document model, collaboration

Thread R18 · status: **report v1, 2026-12-07** · research only, no product code changed.
Binding inputs: D2/D25 (clean-room), D6/D44/D61 (look-alikes), D27 (areas), D58–D60, D64–D66.
Builds on R1 (Live behaviour), R10 (formats, `als_dump.py`), R14 (theme format), `src/io/als.zig` (import), `src/core/project.zig`.
Parallel: R19 (FL Studio), R20 (Pro Tools, later). Nothing here is decided; choices are in §7.

**Deliverables**

| file | what |
|---|---|
| `docs/research/R18-ableton.md` | this report |
| `design/concepts/R18-live12-workspace.html` | board: the Live-style workspace drawn as 3DAW areas with the preset palette (Arrangement/Session, devices/clip/stacked, browser, groove pool, arrangement mixer, automation lanes, light/dark, size tags) |
| `design/presets/live12.zon` | workspace + palette preset proposal (area tree, editor sections, 41 shortcuts, colour roles) |
| `experiments/R18-ableton/als_features.py` | feature sweep over `.als` sets (330 of Jorik's sets, 32 s) |
| `experiments/R18-ableton/sweep-summary.json` | sweep result, aggregate only (no set names) |
| `experiments/R18-ableton/rt_check.py` | round-trip check: parse a set, re-emit Live's XML text, compare bytes |
| `experiments/R18-ableton/ladder.py` | builds the preset greys from the measured lightness ladder + 3DAW tint (`--check` verifies) |
| `experiments/R18-ableton/workspace_schema.zig` | typed shape of a workspace preset; `zig run … -- design/presets/live12.zon` parses it (passes) |

---

## 1. Answer in short

1. **Layout.** Live 12 is one fixed topology: control bar · left column (browser, groove pool, Info) · right column (overview, main view = Arrangement *or* Session, detail = Device chain *or* Clip editor *or both stacked*) · status bar. Every panel is a show/hide toggle with a ⌘⌥ key, a divider drag, and a focus key (⌥0–⌥8). On D27 it is a 12-node area tree (`live12.zon`). **3DAW today has 3 of the 9 panels** (transport bar, arrangement, bottom area switching devices/piano roll) and no area tree or preset loader. Biggest gaps: **Session view, browser, area tree + preset file, clip panels/sample editor, arrangement mixer strip, overview, Info view, right-hand track headers.**
2. **Measured sizes from Live's own view state** in 330 saved sets: arrangement lane **68 pt** default, in **17 pt steps** (17 folded, 51, 68, 85); take lane **51**; Session strip **93** (main 103); mixer volume section **120**; MIDI expression lane **41** (minimised 25). Live's arrangement view width in those sets is most often **1041 pt**, which fits a 1512 pt window minus a 260 pt browser and a 210 pt header column. Chrome heights stay R1 estimates.
3. **Palette.** Live 12 ships 18 theme files with **200 colour roles**. Its default dark theme is a neutral grey ladder (CIELAB L* 8 → 74), noticeably **lighter and lower-contrast than our Studio Dark** (panel L* 23 vs 16, text L* 74 vs 91). Accents: warm orange = "chosen", cyan = range/alternative, green = play, red = record, blue = pre-listen, red-orange = automation, teal = modulation, violet = scale. The preset keeps that ladder (re-tinted) and maps every role to **our own** accent tokens. *How the ladder was measured needs Jorik's OK (§3.1).*
4. **Document model.** A set is `LiveSet` → tracks (audio/MIDI/group/return + main + pre-hear) → mixer, routing, main/freeze sequencers (arrangement clips, session slots), take lanes, device chains (racks nest), automation envelopes addressed by global pointee ids; plus scenes, locators, transport, groove pool, scale/tuning, ~40 view-state keys. 3DAW imports tracks, groups, returns, sends, arrangement clips with warp, notes, VST3/AU state, EQ Eight and Utility. **Top gaps by Jorik's sets:** built-in devices (318 sets, 2 720 devices), scale/key (301), custom clip fades (257 sets, 17 178 clips), take lanes (201 sets, 3 679 clips), arm/monitoring state, groove pool (123), devices switched off (127), automation (78 sets, 371 envelopes, 9 402 points), racks (20 sets, 552 chains), clip colours (41 % of colour indices ≥ 16 are folded into our 16-colour palette). Session view, follow actions, note chance, MPE and clip envelopes are nearly unused by Jorik (0–4 sets) but matter for collaborators.
5. **Round-trip.** A 40-line re-serialiser reproduces **318 of 330 sets byte for byte**; the 12 others were not written by Live but by Jorik's own `aibleton` generator. So a **patch-mode writer** (keep Live's tree, patch what changed) is feasible and lossless for anything 3DAW does not touch. Generate mode stays risky until a set we write has been opened by Live.
6. **Collaboration.** Keep the original `.als` tree as a content-addressed blob in the `.3daw` project, give every imported entity an *origin key* into it, sync both through Loro, and write back by patching. A Live user's new save comes back in as a three-way merge. Our own devices survive the trip into Live only if we also ship them as **VST3/AU** (CLAP wrapper); otherwise they are rendered or dropped with a warning.

---

## 2. Layout architecture

### 2.1 Method and sources

- Live 12 manual chapters read through the web (2026-12-07): Keyboard Shortcuts, Live Concepts, Working with the Browser, Arrangement View, Clip View, Editing MIDI, Mixing, Session View, Launching Clips, Using Grooves, Using Tuning Systems, First Steps. Cited as [KS], [LC], [BR], [AV], [CV], [EM], [MX], [SV], [LCl], [GR], [TS], [FS]; URLs in §8.
- R1 §2 (earlier manual reading and observation) for what is not repeated here.
- **Live's own saved view state**: every `.als` stores panel toggles and sizes (`ViewStates`, `TrackHeaderWidth`, `LaneHeight`, `ViewStateSesstionTrackWidth` [sic], `MidiEditorLaneModel/Size`, `SequencerNavigator/ClientSize` …). Read from Jorik's 330 sets (D25: data files the program writes). These are Live's internal pt at the user's zoom; Jorik's sets were saved at 100 % (the values are the same everywhere).
- Not done: screenshots of the running Live (Live was not running; opening it would need Jorik's computer-use approval). Chrome heights (control bar, overview, status bar, detail default) stay R1 estimates ±20 %.

### 2.2 Every view and panel

| # | Panel | Position | Default size (pt) | Show/hide | Focus | Resize / collapse | Source |
|---|---|---|---|---|---|---|---|
| 1 | **Control bar** | top, full width | ≈ 30 (est.) | always | ⌥0 | fixed height; groups can be hidden from its context menu | [LC 3.1], R1 |
| 2 | **Browser** | left column | ≈ 260 (sidebar ≈ 110 + content) | ⌘⌥B or ⌘⌥5, control-bar toggle | ⌥5 | drag right edge (width), middle divider (sidebar/content), bottom edge (height); dragging its bottom edge down closes Info **and** the Detail view; View ▸ Full-Height Browser | [BR], [KS 42.1] |
| 2a | — Collections | browser sidebar | rows ≈ 20 | — | — | 7 colour labels, keys 1–7 | [BR 4.5] |
| 2b | — Library labels | browser sidebar | | edit mode hides labels | | All, Sounds, Drums, Instruments, Audio Effects, MIDI Effects, Modulators, Max for Live, Plug-Ins, Clips, Samples, Grooves, Templates, Tunings | [BR 4.6] |
| 2c | — Places | browser sidebar | | | | Packs, Splice, Cloud, Push, User Library, Current Project, user folders, Add Folder | [BR 4.7] |
| 2d | — Filter view, tags | above content list | | ⌘⌥G; tag editor ⌘⇧E | | tag groups per label; Similar Sounds ⌘⇧F; history ⌘[ ⌘]; preview toggle, ⇧↩ previews; Q hot-swap | [BR 4.2–4.4], [KS 42.22] |
| 3 | **Groove pool** | section of the left column (Browser config menu) | (est. 140) | ⌘⌥6 | ⌥6 | columns Base, Quantize, Timing, Random, Velocity; Global Amount ≤ 130 % (also in control bar) | [GR 14.1], [BR] |
| 4 | **Tuning section** | left column, hidden by default | | Browser config menu | | Tuning, Octave, Note, Ref. pitch, lowest/highest note | [TS 15.1] |
| 5 | **Learn view** (lessons; Live 12's name for the old Help view) | left side (position to confirm) | | ⌘⌥7, Help menu | ⌥7 | close with X | [FS 2.2.1], [KS 42.1] |
| 6 | **Info view** | bottom-left, under the browser | ≈ 120 high | `?` key or bottom-left toggle ("Shift?" in the shortcut table; the two pages disagree) | | hover help for any control, plus user "Info Text" | [FS 2.2.2] |
| 7 | **Overview** | top of the right column, Arrangement only | ≈ 16 (est.) | ⌘⌥O | | drag to scroll/zoom; double-click zooms out | [AV 6.1] |
| 8 | **Main view: Arrangement** | right column, fills | lanes 68 (measured) | Tab ⇄ Session (unless "Tab moves focus" is on, then ⌥1/⌥2) | ⌥2 | track height: split line, ⌥+/⌥−, ⌥-drag all, H optimise; W, Z, X zoom | [AV], [KS 42.2] |
| 8a | — track headers | **right** of the lanes | ≈ 210 (est.) | | | width grows with mixer sections | R1, [AV 6.15] |
| 8b | — take lanes | under each track | 51 per lane (measured) | ⌘⌥U; add lane ⇧⌥T | | folded by default (`AreTakeLanesFolded`) | [KS 42.17] |
| 8c | — automation lanes | under each track | follows lane height | **A** (automation mode) | | per-parameter lanes; Lock Envelopes switch | [AV 6.1] |
| 8d | — locators, loop brace, scrub area | top of lanes | ruler ≈ 22 | | | locators set/rename ⌘R / delete | [AV 6.4] |
| 8e | — **Arrangement mixer** (Live 12) | bottom strip of the Arrangement | volume section 120 (measured) | ⌘⌥M or bottom-right toggle | ⌥⇧M | sections In/Out ⌘⌥I, Sends ⌘⌥S, Returns ⌘⌥R, Track Delay, Crossfader, Performance Impact | [AV 6.15], [MX] |
| 9 | **Main view: Session** | right column, fills | strip 93 (main 103) measured; slot ≈ 20 | Tab | ⌥1 | drag track title edges (narrow to launch buttons only), ⌥-drag all; scene tempo/sig revealed by dragging main header edge | [SV 7.2] |
| 9a | — clip-slot grid, stop buttons | | | | | ↩ launch; arrows move | [SV] |
| 9b | — scene column (Main track) | right edge of grid | 103 | | | scene tempo/signature, follow actions | [SV 7.2.1] |
| 9c | — Session mixer | under the grid | volume section 120 (measured) | ⌘⌥M; sections ⌘⌥I/S/R | | drag the top to grow meters (adds dB ticks, numeric field) | [MX 18.1.1] |
| 10 | **Detail: Device view** | bottom of the right column | ≈ 230 (est.) | ⌘⌥4; double-click a track title | ⌥4 | drag top border; drag to bottom closes; devices fold by double-clicking their title | [LC 3.12], R1 |
| 10a | — racks: chain list, macros, variations | left of each rack, foldable | | | | 8 → 16 macros, macro variations, chain zones | R1, R10 |
| 10b | — Max for Live devices | in the chain like any device; Max editor is a separate window | | | | — | R1 |
| 11 | **Detail: Clip view** | bottom of the right column | ≈ 230 (est.); ⌘⌥E full height (R1) | ⌘⌥3; double-click a clip | ⌥3; clip panel ⌥8, panels ⌥⇧P | panels left (fold by double-clicking the title bar; View ▸ arrange panels vertically/horizontally/auto); editor right | [CV 8.1] |
| 11a | — clip panels | left of the editor | (est. 210) | | | Main (start/end/loop, signature, groove + Commit, **scale**), Extended (launch, follow actions, bank/program), Audio / Pitch & Time utilities, **Transform** and **Generate** | [CV 8.2–8.6] |
| 11b | — editor tabs | | | ⌥Tab cycles | | audio: Sample · Envelopes; MIDI: Notes · Envelopes · MPE | [CV 8.1.3] |
| 11c | — MIDI note editor | | lanes 41 (measured) | | | Fold F, Fold-to-Scale G, Highlight Scale K, Focus N (multi-clip, ≤ 8 clips); velocity lane on, chance lane off by default; time ruler drag zoom/scroll; note ruler C-2…C8 or tuning subset or drum pads | [EM 10], [TS] |
| 11d | — scale & tuning (Live 12) | clip Main panel + control bar | | | | per-clip Root + Scale name and Scale Mode; a loaded tuning (Scala `.scl` / `.ascl`) hides the scale choosers and disables "Use Current Scale" in scale-aware devices; per-track Bypass Tuning | [CV 8.2.4], [TS 15.1] |
| 12 | **Clip + Device stacked** (Live 12) | detail area split in two | | ⌥-click either view toggle | | clip editor above, devices below | [KS 42.1], [LC 3.12] |
| 13 | **Status bar** | bottom, full width | ≈ 20 (est.) | always | | messages, analysis progress, view toggles | R1, [LC] |
| 14 | Second window, video, plug-in windows, full screen | floating | | ⌘⇧W · ⌘⌥V · ⌘⌥P · ⌃⌘F | | | [KS 42.1, 42.4] |

**Focus model** ([KS 42.2, 42.26], [FS 2.3.1]): exactly one view has keyboard focus. ⌥0–⌥8 move it (control bar, Session, Arrangement, Clip, Device, Browser, Groove pool, Learn, clip panel). Live 12's Navigate menu adds "Use Tab to Move Focus": then Tab/⇧Tab walk controls, ⌥Tab walks a mixer row, and view swapping moves to ⌥1/⌥2. A display option ("Outline View in Focus") draws a border round the focused view. Arrow keys move clips when "Move Clips with Arrow Keys" is on (default).

**Saved view state** (what Live stores per set, so a Live-style preset can also be *initialised from a set*): Arrangement/Session mixer sections on/off (`ViewStates/*`, 22 flags), which detail view is open in each window, the selected document view, FX-slot count, session strip widths, lane heights, take-lane folding, MIDI expression-lane sizes, arrangement scroll/zoom (`SequencerNavigator`). Observed in Jorik's sets: the Arrangement mixer was off in all 328 sets that store the flag; Session mixer on with I/O, sends and returns; Overview on in Arrangement; scene tempo/signature hidden; detail open on clip in 166, on devices in 162.

### 2.3 Measured sizes (Live's saved view state, 330 sets)

| value | n | result |
|---|---|---|
| Arrangement lane height (`LaneHeight`) | 4 776 | 68 ×2 735, 85 ×1 292, 51 ×398, 17 ×203 → default **68**, **17 pt quantum**, folded **17** |
| Take-lane height | 3 219 | **51** in every case |
| Session strip width | 4 770 | **93** ×4 112, 74 ×330 (one per set: pre-hear track), 103 ×297 (main), 84 ×31 |
| Session / Arrangement mixer volume section | 328 / 151 | **120** everywhere |
| FX slot count (Session mixer) | 330 | **4** |
| MIDI expression lane | 2 270 | **41**, minimised **25** |
| Arrangement view client size (`SequencerNavigator/ClientSize`) | 330 | width median 884, most common **1041**; height median 594, most common 767 |
| `TrackHeaderWidth` | 330 | 93 (322 sets) — same value as the session strip; meaning unclear |

Consistency check: at the 1512 pt reference window, 1512 − 260 (browser, est.) − 210 (header column, est.) − 1 = 1041, the most common arrangement width. That supports both estimates but doesn't prove them.

### 2.4 Proportions at common window sizes (Live-style preset, all panels at default)

Chrome: control bar 30 + overview 16 + detail 230 + status 20 + 4 dividers; browser 260.

| window (pt) | main view | share of window | tracks visible at 68 | browser share | detail share | 3DAW today's arrangement |
|---|---|---|---|---|---|---|
| 1280 × 800 | 1019 × 500 | 50 % | 7 | 20 % | 29 % | 1280 × 543 |
| 1440 × 900 | 1179 × 600 | 55 % | 8 | 18 % | 26 % | 1440 × 643 |
| **1512 × 982** (14" MBP) | 1251 × 682 | 57 % | 9 | 17 % | 23 % | 1512 × 725 |
| 1728 × 1117 (16" MBP) | 1467 × 817 | 62 % | 11 | 15 % | 21 % | 1728 × 860 |
| 1920 × 1080 | 1659 × 780 | 62 % | 11 | 14 % | 21 % | 1920 × 823 |
| 2560 × 1440 | 2299 × 1140 | 71 % | 16 | 10 % | 16 % | 2560 × 1183 |

Live keeps panels at fixed pt sizes; only the main view grows. The preset does the same (fixed sizes, `size = 0` = grow).

### 2.5 Mapping onto the D27 area model

3DAW today (`src/ui/view.zig` `Layout`, `areas_ui.zig`, docs/m5/layout.md): a **fixed** layout — transport bar 40 pt, ruler 22, arrangement with headers on the **left** (220 pt, 150–600), bottom area 194 pt switching **devices ⇄ piano roll**, collapsing to a 22 pt strip under 72 pt, ⇧Tab restores. Two draggable dividers. Sizes are session-only view state. No area split/join, no workspace file, no browser.

| Live panel | 3DAW editor/area today | Status | Needed for the preset |
|---|---|---|---|
| Control bar | transport bar | have (40 pt) | groups: tempo/tap/sig/metronome/quantize · transport · loop/punch · draw/key/MIDI map · CPU; 30 pt height option |
| Browser | ⌘K palette (D50), sounds search | **missing** | `browser` editor: sidebar labels + list + filter/tags; full-height mode |
| Groove pool | — | **missing** (no groove model) | `groove_pool` editor + core groove entity |
| Tuning / Learn / Info | — | **missing** | `info` editor (hover text from the MCP tree's labels, D13); `learn` optional |
| Overview | — | **missing** | `overview` bar editor |
| Arrangement | arrangement | have | headers-right option, 68 pt default + 17 pt steps option, locators, take lanes, automation lanes per parameter, lock-envelopes flag |
| Arrangement mixer | mixer controls in headers (M4) | partial | bottom mixer section with I/O / sends / returns / delay / crossfader / perf toggles |
| Session | — | **missing** | `session` editor + core session slots/scenes (§4) |
| Device view | device rack (M5) | have | rack chains/macros UI (R7), fold per device |
| Clip view | piano roll only | partial | clip panels (left 210), sample editor, envelopes tab, MPE tab, scale/tuning, Transform/Generate |
| Clip + Device stacked | — | **missing** | detail area becomes a column with two areas (just an area split) |
| Status bar | — | **missing** | `status_bar` bar |
| Second window, floating plug-in windows | plug-in editor docks/floats (D54) | partial | second OS window hosting another area tree |

**What a workspace preset file needs** (implemented as `live12.zon`, parsed by `workspace_schema.zig`):
1. an **area tree** (`row`/`column`/`area`/`bar` nodes with id, size in pt or grow, min, max, collapse kind `hide`/`strip`/`full_height`, editor, alternative editors that a swap key cycles);
2. **editor sections** switched per preset (mixer sections, lane sizes, header side, panel visibility);
3. a **keymap** of view actions (show/hide, swap, stack, focus, modes) bound to keys, Live's functional bindings by default (R1 Q2 still open);
4. a **focus order**;
5. a **theme reference** plus colour overrides and a Live-role → token map (§3);
6. `source` per size (measured / estimate / ours) so measurements can replace estimates later.
Presets hold view state only: they are per user, never in the CRDT (R1 §5.0). A preset can also be **initialised from a set's own view state** on `.als` import (lane heights, strip widths, open detail view, mixer flags).

---

## 3. Design palette

### 3.1 How it was measured — and a flag for Jorik

Live ships its themes as plain XML files (`Contents/App-Resources/Themes/*.ask`, 18 themes, each `<Theme><RoleName Value="#rrggbb[aa]"/>…`). I read them in place to get the **role vocabulary** and to compute **CIELAB lightness, chroma and hue per role**. Nothing was decompiled (D25 holds), and no Live hex value is copied into the repo: the preset's greys come out of `ladder.py` from rounded L* targets and 3DAW's own tint, and every accent is an existing 3DAW token.

This is the same grey zone R10 flagged when it read the `.alc` clips in the app bundle: D25 names data files *we* create, and `design/tokens.json` says none of its values were "sampled or colour-picked from Ableton Live screenshots, theme files or binaries". The preset is a separate file and keeps that promise for `tokens.json`, but **Jorik should confirm the read was acceptable or strike §3.2–3.3** (§7, Q1). The alternative is to measure screenshots of the running Live (needs his OK for computer use).

### 3.2 Role vocabulary and measured ladder

200 roles per theme. Grouped:

| group | roles (examples) |
|---|---|
| surfaces | `Desktop`, `SurfaceArea` (gaps between panels), `SurfaceBackground`, `DetailViewBackground`, `SurfaceHighlight`, `SurfaceAreaFocus`, `DisplayBackground`, `MeterBackground`, `PreferencesTab` |
| controls | `ControlBackground`, `ControlForeground`, `ControlFillHandle`, `ControlOn/OffForeground`, `ControlDisabled`, `ControlContrastFrame`, `ControlSelectionFrame`, `ViewControlOn/Off`, `Poti`, `PotiNeedle`, `BipolarPotiTriangle` |
| state | `ChosenDefault`, `ChosenAlternative`, `ChosenPlay`, `ChosenRecord`, `ChosenPreListen`, `ChosenAlert`, `ImplicitArm`, `Alert`, `Progress` |
| ranges / learn | `RangeDefault`, `RangeEditField(2,3)`, `LearnMidi`, `LearnKey`, `LearnMacro` |
| selection & focus | `SelectionBackground/Foreground`, `StandbySelection*`, `SelectionFrame`, `MainViewFocusIndicator` |
| timeline | `LoopColor`, `OffGridLoopColor`, `ArrangementRulerMarkings`, `GridLineBase`, `GridGuideline`, `ArrangerGridTiles`, `TakeLaneTrackHighlighted`, `FreezeColor` |
| clips | `Clip1…16` (clip-state shades), `ClipText`, `ClipBorder`, `BackgroundClip`, `DeactivatedClipHeader`, `MutedAuditionClip`, `WaveformColor`, `DimmedWaveformColor` |
| automation & modulation | `AutomationColor`, `AutomationDisabled`, `AutomationMouseOver`, `AutomationTransformTool*`, `Modulation*` |
| MIDI | `VelocityColor`, `NoteProbability`, `MidiNoteMaxVelocity`, `PianoBlack/WhiteKey`, `MidiEditorBlackKeyBackground`, `ScaleAwareness`, `ExpressionLaneHeaderHighlight` |
| meters | `Maximum`, `AboveZeroDecibel`, `ZeroDecibel`, `BelowZeroDecibel1/2`, `Minimum` |
| devices | `SpectrumDefault/AlternativeColor`, `ThresholdLineColor`, `GainReductionLineColor`, `Input/OutputCurveColor`, `Operator1–4`, `DrumRackScroller*`, `KeyZone*`, `VelocityZone*`, `RetroDisplay*` |
| browser | `BrowserBar`, `BrowserTagBackground`, `BrowserSampleWaveform`, `TreeColumnHead*`, `TreeRowCategory*`, `SearchIndication` |

Theme family: **Default {Dark, Light} × {Neutral, Warm, Cool} × {Medium, High}** contrast, plus Classic Medium Dark/Light and 4 named themes. Warm/Cool shift only the greys (chroma 4–7 at hue ≈ 60° or ≈ 285°); accents are identical across the family. High contrast darkens the base surfaces by 1–4 L* and brightens text by 12 L*.

Measured ladder, Default Dark Neutral Medium (L* = CIELAB lightness; chroma 0 for all greys):

| role | L* dark-medium | L* dark-high | L* light-medium | 3DAW Studio Dark today |
|---|---|---|---|---|
| DisplayBackground / MeterBackground | 8 | 4 | 39 | `surface.inset` 8 |
| ControlBackground | 11 | 7 | 83 | — |
| SurfaceArea (gaps) | 14 | 11 | 46 | `bg.app` 11 |
| Desktop | 17 | 14 | 54 | — |
| SurfaceBackground | 23 | 22 | 68 | `surface.panel` 16 |
| DetailViewBackground | 26 | 27 | 80 | — |
| SurfaceHighlight | 30 | 32 | 76 | `surface.raised` 20 |
| ControlFillHandle | 40 | 47 | 83 | — |
| TextDisabled | 49 | 61 | 46 | `text.dim` 46 |
| LoopColor | 60 | 74 | 26 | — |
| ControlForeground (text) | 74 | 86 | 6 | `text.primary` 91 |

Accents (same in every Default theme, dark): chosen L* 77 h 68° (orange), alternative/range L* 72 h 211° (cyan), play L* 75 h 159° (green), record L* 60 h 28° (red), pre-listen L* 45 h 282° (blue), alert L* 59 h 44°, automation L* 59 h 33° (red-orange, C 79 = the most saturated role), modulation L* 58 h 215° (teal), scale awareness L* 68 h 305° (violet). Text on lit controls is near-black (L* 2), and clip text is black: Live puts dark text on bright clip colours.

**What this says about Live's look**: surfaces are mid-dark rather than near-black, panels are separated by a *darker* gap (SurfaceArea) instead of lines, text is soft grey (≈ 5.5:1 on panels), and colour is reserved for state. 3DAW's Studio Dark is darker and higher-contrast, closer to D58's brutal base. The Live-style preset therefore needs its own grey set, not just a different layout.

### 3.3 Type, density, control vocabulary

- **Type**: Live bundles its own sans (regular, bold, light; a "Small" cut for UI) plus Noto CJK. We don't use it (D44). Preset keeps Inter 11 px (D35) and JetBrains Mono for values. UI text in Live reads ~10–11 pt at 100 % (R1 estimate). Live zooms the whole UI 50–200 %; ours is 75–200 % plus per-area zoom (D35).
- **Density**: rows 20, lanes 17-pt quantum (17/51/68/85), session slot ≈ 20, strips 93, mixer volume 120, expression lanes 41/25. Our `density.default` is tighter in track height (48) and looser in headers (220 vs ≈ 210 right-side). The preset sets track height 68 for the Live-style workspace only.
- **Control vocabulary** (roles + manual): rotary "poti" with needle and bipolar triangle; slider/number boxes dragged vertically, double-click to type (A4); toggle buttons lit in the "chosen" colour with dark text; clip-slot launch triangles and stop squares; track activator (number box), solo, arm; meters with 0 dB/above-0 colour steps; browser rows with category headers; LCD-style "retro displays" for device graphs. Mapped to R14's control grammar: knob `ring`/`dial` → poti, bar `fill` → slider, chip → toggle, readout → number box, meter `bar` → meter. No new widget type is needed except **clip slot** (launch/stop/record states) and **scene launch**.

### 3.4 Proposal (in `live12.zon` → `theme`)

- `base = studio-dark`, `variant = live-medium`: 11 grey tokens at the measured L* steps with 3DAW's cool tint (h 262°, C 2), e.g. `surface.panel #35373a`, `bg.app #222426`, `text.primary #b4b6b9`. `ladder.py --check` verifies every grey is within 0.6 L* of its target.
- Accents are **3DAW tokens unchanged** (`accent #f2a33a`, `state.play #62d26f`, `state.record #ff4b4b`, `automation #e5484d`, `modulation #4cc2d6`), plus three new tokens the Live-style workspace needs: `accent.alt` (range/alternative), `state.cue` (pre-listen, ours `#5b7fd6`), `scale.highlight` (ours `#b58cff`), `text.on.accent`, `control.well`, `control.fill`, `loop.bar`, `surface.detail`, `bg.desktop`.
- 24 Live roles mapped to tokens, so a future importer of user `.ask` themes (Q3) has a table to fill.
- High-contrast and light variants are produced by the same script (`dark.high`, `light` columns).

---

## 4. Document model ("DOM") of a Live set

### 4.1 The tree (Live 12.0–12.2 schema, `MinorVersion 12.0_12xxx`)

```
Ableton(MajorVersion=5, MinorVersion, SchemaChangeCount, Creator, Revision)
└─ LiveSet
   ├─ NextPointeeId, OverwriteProtectionNumber, LomId…
   ├─ Tracks/ {AudioTrack | MidiTrack | GroupTrack | ReturnTrack} Id=
   │   ├─ Name{EffectiveName, UserName, Annotation, MemorizedFirstClipName}, Color (0–69), TrackGroupId (-1 = top)
   │   ├─ TrackDelay{Value, IsValueSampleBased}, TrackUnfolded, LinkedTrackGroupId, Freeze, SavedPlayingSlot
   │   ├─ AutomationEnvelopes/Envelopes/AutomationEnvelope{EnvelopeTarget/PointeeId, Automation/Events/{Float|Bool|Enum}Event(Time,Value[,CurveControl1X/1Y/2X/2Y])}
   │   ├─ TakeLanes/TakeLanes/TakeLane(Id){Height, IsContentSelected, Name, Annotation, ClipAutomation/Events/{AudioClip|MidiClip}}, AreTakeLanesFolded
   │   └─ DeviceChain
   │       ├─ AutomationLanes (view: which parameter lanes are shown, LaneHeight)
   │       ├─ {Audio|Midi}{Input|Output}Routing{Target, UpperDisplayString, LowerDisplayString, MpeSettings}
   │       ├─ Mixer{On, Sends/TrackSendHolder/Send, Speaker(mute), SoloSink, PanMode, Pan, SplitStereoPanL/R, Volume, CrossFadeState, ViewStateSessionTrackWidth}
   │       │     every parameter = {Manual, MidiControllerRange, AutomationTarget Id, ModulationTarget Id}
   │       ├─ MainSequencer{ClipSlotList/ClipSlot/ClipSlot/Value/{AudioClip|MidiClip}, MonitoringEnum, Recorder,
   │       │                Sample/ArrangerAutomation/Events/AudioClip | ClipTimeable/ArrangerAutomation/Events/MidiClip,
   │       │                MidiControllers (MIDI CC targets), per-clip modulation targets (Volume, Transposition, GrainSize, Flux, SampleOffset…)}
   │       ├─ FreezeSequencer (same shape, frozen audio)
   │       └─ DeviceChain/Devices/<device>…   (built-in by tag | PluginDevice | AuPluginDevice | Mx* | *GroupDevice)
   │             racks: Branches/<Audio|Instrument|Midi|Drum>Branch{Name, DeviceChain/…/Devices, MixerDevice, ZoneSettings, BranchSelectorRange},
   │                    MacroControls.0–15, MacroDisplayNames.N, NumVisibleMacroControls, MacroVariations/MacroSnapshots, ReturnBranches (drum)
   ├─ MainTrack (Live ≤ 11: MasterTrack): Mixer adds Tempo, TimeSignature, GlobalGrooveAmount, CrossFade; main devices; automation (tempo/signature)
   ├─ PreHearTrack (preview bus)
   ├─ SendsPre/SendPreBool  (per return)
   ├─ Scenes/Scene(Id){Name, Annotation, Color, Tempo, IsTempoEnabled, TimeSignatureId, IsTimeSignatureEnabled, FollowAction}
   ├─ Transport{LoopOn, LoopStart, LoopLength, LoopIsSongStart, CurrentTime, PunchIn/Out, MetronomeTickDuration, DrawMode}
   ├─ Locators/Locators/Locator(Id){Time, Name, Annotation}
   ├─ GroovePool{Grooves/Groove(Id){Name, Clip/Value/MidiClip, Grid, QuantizationAmount, TimingAmount, RandomAmount, VelocityAmount}}
   ├─ ScaleInformation{Root, Name}, InKey (Scale Mode), TuningSystems, NoteSpellingPreference, AccidentalSpellingPreference
   ├─ GlobalQuantisation, AutoQuantisation, Grid, SoloInPlace, CrossfadeCurve, LatencyCompensation, LinkedTrackGroups
   ├─ NoteAlgorithms (last-used settings of the 13 MIDI Transform/Generate tools)
   └─ view state: ViewStates (22 flags), SequencerNavigator, TrackHeaderWidth, ExpressionLanes, ContentLanes, ViewData (JSON)…
```

**Clip** (`AudioClip` / `MidiClip`, `Time` = arrangement position in beats): `CurrentStart/End`, `Loop{LoopStart, LoopEnd, StartRelative, LoopOn, OutMarker, HiddenLoopStart/End}`, Name, Annotation, Color, `LaunchMode` (Trigger/Gate/Toggle/Repeat), `LaunchQuantisation`, `TimeSignature/TimeSignatures/RemoteableTimeSignature{Numerator, Denominator, Time}`, `Envelopes/Envelopes/ClipEnvelope{EnvelopeTarget/PointeeId, Automation, LoopSlot}`, `Legato`, `Ram`, `GrooveSettings/GrooveId`, `Disabled`, `VelocityAmount`, `FollowAction{FollowTime, IsLinked, LoopIterations, FollowActionA/B, FollowChanceA/B, JumpIndexA/B, FollowActionEnabled}`, `Grid`, `IsInKey`, `ScaleInformation`.
Audio adds `SampleRef/FileRef{RelativePathType, RelativePath, Path, Type, LivePackName, LivePackId, OriginalFileSize, OriginalCrc}, LastModDate, DefaultDuration, DefaultSampleRate`, `Onsets/UserOnsets`, `WarpMode` + per-mode parameters, `Sync`, `HiQ`, `Fade`, `Fades{FadeIn/OutLength, …CurveSkew, …CurveSlope, CrossfadeInState, IsDefaultFadeIn/Out}`, `PitchCoarse/Fine`, `SampleVolume`, `WarpMarkers/WarpMarker(SecTime, BeatTime)`, `IsSongTempoLeader`.
MIDI adds `Notes/KeyTracks/KeyTrack{MidiKey, Notes/MidiNoteEvent(Time, Duration, Velocity, VelocityDeviation, OffVelocity, Probability, IsEnabled, NoteId)}`, `PerNoteEventStore/EventLists` (MPE), `NoteProbabilityGroups`, `BankSelectCoarse/Fine`, `ProgramChange`, note-editor fold/zoom state.

**New facts found here** (beyond R10):
- **Curved automation is stored on the event**: `FloatEvent … CurveControl1X/1Y/2X/2Y` (a cubic Bézier per segment, the same four numbers the Live API calls `control_coefficients`). Closes R10 Q9. In Jorik's sets: 8 events in 2 sets.
- Attribute values that contain `"` are written with **single quotes** (`ViewData='{"push-…"}'`); newlines in attributes as `&#x0A;`; an emptied list keeps its line break (`<Sends>\n\t…</Sends>`). A writer must match this to stay byte-exact (§4.5).
- Live clip colours are indices **0–69**; 41 % of all colour values in the corpus are ≥ 16.
- Arm lives in `MainSequencer/Recorder/IsArmed`; monitoring in `MonitoringEnum`.

### 4.2 Live entity ↔ 3DAW core ↔ importer

| Live entity | 3DAW core (`project.zig`) | `als.zig` today |
|---|---|---|
| tempo, main time signature | `tempo_bpm`, `beats_per_bar` | imported (tempo automation → constant, warned) |
| Audio/MIDI track | `Track{kind}` | imported |
| Group / Return / Main | `TrackRole.group/ret/main`, `parent` | imported (M4) |
| Mixer volume/pan/mute/solo | `gain_db`, `pan`, `mute`, `solo` | imported |
| arm, monitoring, input routing | `arm`, `input` (u8), `midi_in_*` | **not imported** |
| split-stereo pan, track delay, crossfade A/B | — | not modelled |
| sends + pre/post | `sends[12]` | imported |
| output routing to other tracks / sidechain sources | `Device.sidechain` | **not imported** |
| arrangement audio clip | `Clip` (one per loop pass) | imported, looped clips expanded |
| warp (mode, markers), transpose | `Warp`, `WarpMarker` | imported (warped clips); unwarped pitch dropped |
| clip gain | `Clip.gain_db` | imported |
| clip fades / crossfades | `fade_in/out`, `FadeShape` | **not imported** (counted) |
| arrangement MIDI clip, notes | `MidiClip`, `Note` | imported; disabled → muted |
| note chance, velocity range | — (A13 per-note expression only) | dropped (counted) |
| release velocity | — | dropped |
| MPE per-note envelopes | `Note.bend/pressure/timbre/pan` (one value, not a curve) | not imported |
| take lanes | — | **skipped** (the comp is imported) |
| session slots, scenes | — | **skipped** |
| follow actions, launch mode/quantize, legato | — | not modelled |
| clip envelopes | — (`Lane` = shaper lanes, not envelopes) | counted |
| track automation | `AutoLane` + `AutoPoint{bend}` | **skipped** (counted) |
| curved segments (Bézier) | `AutoPoint.bend` (one number) | — |
| tempo / signature automation | — | warned |
| locators | — | not modelled |
| arrangement loop, punch | — | not modelled |
| groove pool, clip groove | — | not modelled |
| scale (set/clip), tuning | — (piano roll has a scale tool, view only) | not modelled |
| VST3/AU plug-in + state | `Device.plugin` | imported (VST2 → installed VST3/AU of the same name) |
| EQ Eight, Utility | `eq`, track gain | imported |
| other built-ins (Simpler, Glue, Reverb, Delay…) | `DeviceKind` has our own EQ/comp/delay/sat/limiter/multiband/tune/shaper | **skipped** (no mapping, no placeholder yet) |
| racks (chains, macros, variations, zones) | — (R7 rack model proposed, not in core) | skipped |
| Max for Live devices | — | skipped |
| device on/off | `bypass` | imported for imported devices only |
| colours 0–69 | `u32` colour | **folded mod 16** |
| names, annotations | `Name` (48 bytes) | names imported (truncated at 48) |
| media references | `Media{path}` | resolved, copied/converted |

### 4.3 Sweep over Jorik's sets

`experiments/R18-ableton/als_features.py` over the 330 non-backup sets in `~/Desktop/sound` (Live 12.0.5 ×175, 12.2.7 ×150, 12.0.15 ×2, 11.3.11 ×2, 12.1 ×1); 0 failures, 32 s. Per set: median 11 tracks (p90 20, max 82), median 87 clips (p90 566, max 3 458). Totals: 2 724 audio, 359 MIDI, 388 group, 639 return tracks; 71 424 arrangement audio clips, 2 793 arrangement MIDI clips, 63 735 notes. Full numbers in `sweep-summary.json`.

### 4.4 Gaps ranked by how many sets use them

"sets" = sets (of 330) where the feature appears with a non-default value.

| rank | gap (not imported or not modelled) | sets | instances | core change needed |
|---|---|---|---|---|
| 1 | **Built-in Live devices** (not EQ8/Utility): Simpler 593, Glue Compressor 524, Reverb 357, Delay 333, Compressor 154, Chorus 77, Multiband 72, Echo 53, Saturator 53, Overdrive 51, Gate 44, Limiter 30 … | 318 | 2 720 | placeholder device holding the source XML (R10) + mapping to our nearest device where one exists (Glue/Compressor → comp, Delay/Echo → delay, Saturator/Overdrive → sat, Limiter, Multiband); Simpler needs a sampler |
| 2 | **Scale / Scale Mode** (set `InKey` 301, set scale 195; clip `IsInKey` 172 sets / 14 109 clips; MIDI clip scale 48 sets) | 301 | — | project + clip scale (root, name), scale-mode flag; feeds the piano roll's existing scale tool |
| 3 | **Clip fades, custom** (non-default fade in/out) | 257 | 17 178 clips | importer only (core has fades); curve skew/slope (75 sets, 457) need a curve parameter; crossfades (87 sets, 420) need a crossfade model |
| 4 | **Take lanes** | 201 | 3 219 lanes, 3 679 clips | `TakeLane` entity under track, clips on lanes, comp source |
| 5 | **Track arm** | 190 | 191 | importer only (core has `arm`) |
| 6 | **Monitoring state** (`MonitoringEnum` ≠ 1) | 326 | 2 190 tracks | per-track monitor mode In/Auto/Off; value mapping 0/1/2 unverified |
| 7 | **Devices switched off** | 127 | 350 | importer only (bypass) once devices import |
| 8 | **Groove pool** (pool 123 sets, global amount 121, clips using a groove 14 sets / 366) | 123 | 123 grooves | groove entity + clip groove ref + global amount |
| 9 | **Lock-envelope flags** | 120 | 1 077 | per-parameter flag (view/edit behaviour) |
| 10 | **Track automation** (plug-in params 206, built-in 71, pan 58, volume 30, mute 6; 9 402 points; curved 2 sets; bool/enum 11) | 78 | 371 envelopes | importer: map targets → `ParamAddr`; Bézier → `bend` (lossy) or a 4-number curve |
| 11 | **Transport loop on** | 64 | — | loop region in project (or view state) |
| 12 | **User onsets / transient markers** | 88 | 1 296 clips | onset list per clip (stretch) |
| 13 | **Group depth ≥ 2** | 44 | 273 tracks | none (imported); keep as a test case |
| 14 | **Racks** (Instrument 113, Drum 15, Audio Effect 5; 552 chains; nested 2 deep in 8 sets; named macros 16 sets; variations 11 sets; drum returns 5) | 20 | 133 racks | R7 rack model in core: chains, chain mixer, zones, macros (16), variations |
| 15 | **Clip colours ≥ 16** | most | 35 422 values (41 %) | store Live colour index alongside RGB, or a 70-entry palette |
| 16 | **Release velocity ≠ 64** | 14 | 35 578 notes | `Note.release` |
| 17 | **Locators** | 16 | 157 | marker entity |
| 18 | **Max for Live devices** | 13 | 22 | placeholder only (no Max runtime) |
| 19 | **Tempo automation** | 5 | — | tempo map |
| 20 | **Session clips** | 4 | 70 | session slots + scenes (scenes exist in every set: 2 640, default 8/set; 1 set names them) |
| 21 | Clip envelopes | 2 | 5 | envelope lanes on clips (D31 one-lane model) |
| 22 | Split-stereo pan, custom routing, track-to-track routing | 1–2 | 8 / 12 | routing model |
| 23 | Time-signature changes | 1 | — | meter map |
| — | Not used by Jorik at all: follow actions, launch modes/quantize, legato, note chance, velocity deviation, MPE, program change, frozen tracks, track delay, linked tracks, crossfader assignment | 0 | 0 | needed for collaborators' sets, not for Jorik's |

Two readings: **Jorik works in the Arrangement** (4 sets of 330 use Session clips; take lanes in 201); and **built-in devices dominate the loss** (2 720 of 4 557 devices in his sets are Ableton built-ins, and only EQ Eight and Utility of those import). Fades and scale are cheap wins.

Check before trusting: the sidechain count (`SideChain/OnOff` true in 245 sets, 2 204 devices) looked too high to be real use; it is left out of the ranking until checked by hand.

### 4.5 Round-trip: writing `.als` back

**Experiment** (`rt_check.py`): parse each set with a standard XML parser, re-emit it in Live's text style (tab indent, `<Tag Attr="…" />`, single quotes for values that contain `"`, `&#x0A;` for newlines in attributes, emptied lists keep their line break), compare bytes with the original.
**Result: 318 of 330 byte-identical.** The 12 others are all in `aibleton/projects/12_bit_blues/` and were written by Jorik's own generator (`build_als.py`, clones a Live set as a template and renumbers ids), not saved by Live: they differ only in whitespace (several elements on one line). So Live's text form is fully determined by the tree, and **a tree-preserving writer is lossless for whatever it doesn't change**.

What a writer needs:

| need | patch mode (set came from `.als`) | generate mode (native 3DAW project) |
|---|---|---|
| skeleton | the original tree, kept | our own minimal tree; must be proven to open in Live |
| ids | keep existing; new pointees from `NextPointeeId`, then raise it | allocate all; `NextPointeeId` > max |
| unchanged content | untouched (placeholder devices, view state, unknown elements) | absent: Live defaults |
| numbers | keep the original string when the value didn't change; new values in Live's form (shortest round-trip decimal) | same |
| media | `FileRef` with `RelativePath` + `Path`; `OriginalFileSize`, `OriginalCrc` (**CRC algorithm unknown**: test whether Live accepts 0 or recomputes), `LastModDate` | same |
| 3DAW-only data | an XML comment or attribute Live ignores? (unknown; safer: a sidecar `.3daw-meta.json` next to the set) | same |
| our devices | VST3/AU build of the device (Live hosts VST3/AU, **not CLAP**) with state; else render to audio or drop with a warning | same |
| VST2 originals | keep the original `PluginDevice` untouched unless edited | — |
| `.alc` / `.adg` | `.alc` = a one-track set (R10); `.adg` = `GroupDevicePreset` | later |

Feasibility: **patch mode high** (proven base; the work is the mapping table and edit propagation), **generate mode medium** (needs one "open in Live, save, compare" run per schema change: by hand, or computer use with Jorik's OK; LiveBridge cannot open or save sets). Prior art: Jorik's `aibleton/build_als.py` already does template-patch generation (clone a saved Live set, strip it, renumber ids, raise `NextPointeeId`); whether Live opened its output was not checked here.

---

## 5. Collaboration on a Live-origin project

Goal: Jorik and a collaborator co-edit in 3DAW (D14, Loro D38), and a Live user can still open the result and send changes back.

**Model**
1. **Import keeps the source.** On import the original `.als` bytes go into the `.3daw` project as a content-addressed blob (`media/<blake3>.als`, synced like audio, R10 §11.1). The project records `origin = {blob hash, Live version, schema}`.
2. **Origin keys.** Every imported entity gets an `origin` field: a stable path into that tree (track `Id` + type, clip = track + sequencer + `Time` + ordinal, note = clip + `NoteId`, device = chain path + `Id`, automation = `PointeeId`). Live's own ids are stable across saves for tracks, devices, notes (`NoteId`) and automation targets; clips have only sibling-local ids, so their match is positional + content.
3. **Unmapped content rides along.** Placeholder devices carry their XML subtree; unknown clip/track properties are kept in the source blob and found again through the origin key. They are read-only in 3DAW but survive.
4. **Live in the CRDT.** All of the above is ordinary project data, so both collaborators see the same origin keys and placeholders, and either can export.
5. **Export = patch.** Walk the current project, find each entity's origin node, write changed fields, insert new entities as new XML (ids from `NextPointeeId`), delete removed ones, and leave everything else byte-identical (§4.5). New media are written into the set's project folder with relative paths ("collect and save").
6. **Changes from a Live user** arrive as a new `.als`: diff it against the stored source blob (three-way: old source, new Live save, current CRDT state), turn the differences into CRDT commands, then store the new save as the next source. Conflicts on the same field follow LWW with a report; structural conflicts (a track deleted in Live but edited in 3DAW) are listed for the user.

**What breaks the round-trip** and how to handle it:

| issue | mitigation |
|---|---|
| 3DAW-native devices (EQ, shaper, tune …) | ship them also as **VST3/AU** via a CLAP wrapper so Live loads them with state; otherwise freeze to audio on export, with a warning |
| VST2 plug-ins (65 sets of Jorik's, 182 devices) | 3DAW plays them as VST3/AU substitutes; export keeps the original VST2 device unless the user edited it |
| Ableton built-ins | untouched placeholders write back exactly; edits to them are limited to on/off and mapped parameters |
| automation shape | Live: Bézier per segment; ours: `bend` per point. Keep the original four numbers in the origin data until the segment is edited |
| colours | keep Live's index (0–69) next to our RGB |
| notes / names longer than our limits | `Name` is 48 bytes: keep the full source name in origin data |
| media hashing vs paths | export resolves hashes back to files in the Live project folder |
| CRC on `FileRef` | experiment needed (§7, Q6) |
| presence / locking | a Live user has none; their changes are batch merges, so tell the 3DAW side who changed what on re-import |

Effort order: (1) source blob + origin keys in import, (2) patch writer for mixer/clips/notes/fades/automation, (3) re-import three-way merge, (4) VST3/AU builds of our devices, (5) generate mode.

---

## 6. Options compared

**Layout preset fidelity**

| option | for | against |
|---|---|---|
| A. Live-style preset as drawn (headers right, 68 pt lanes, Live greys at measured L*, Live's functional shortcuts) | Live users feel at home; D60 says "as close as possible" | trade-dress question on the greys (§3.1); headers on the right differ from 3DAW Default |
| B. Same topology, 3DAW Default greys and sizes | no measurement-provenance question | looks less like Live; D60's "match closely" weaker |
| C. A plus "import view state from the set" (lane heights, strip widths, open panels) | a set opens looking like it did in Live | more importer work (small) |

Recommendation: **A + C**, greys pending Q1.

**Document-model order** (by the ranking in §4.4): fades + arm + device on/off + colours (importer only) → scale/key → placeholder devices + built-in mapping → take lanes → automation → groove pool → racks → locators/loop → session slots/scenes/follow actions (for collaborators) → MPE/chance.

**Round-trip**: patch mode first (proven base), generate mode after one manual Live open/save test.

---

## 7. Open questions for Jorik

1. **Theme-file read (§3.1).** I read Live's shipped `.ask` theme XML in place for role names and lightness. Keep the derived ladder, strike it and measure screenshots instead (needs computer-use OK), or allow exact Live values in the Live-style preset for your own use (a D61-like exception)?
2. **Track headers** right (Live) or left (3DAW Default) in the Live-style preset? R1 Q3 is still open.
3. **User Live themes**: should 3DAW import a user's `.ask` theme onto our roles (the 24-role map exists)? It touches only the user's own files.
4. **Session view priority**: you use it in 4 of 330 sets. Build it for collaborators now, or after take lanes/automation?
5. **Our devices in Live**: ship 3DAW's native devices also as VST3/AU (CLAP wrapper) so sets round-trip with them, or render them to audio on export?
6. **`.als` write test**: OK to open a set we wrote in Live once (by hand, or computer use) to check generate mode and whether Live accepts `OriginalCrc = 0`? LiveBridge cannot open or save sets.
7. **Info view text**: generate hover help from the MCP tree labels (D13), or write it by hand per control?
8. **Unclear in the manual**: Info view key (`?` vs "Shift ?"), the Learn view's position, the Mac full-screen shortcut, the Follow shortcut (⌥⇧F vs ⌃⇧F). A screenshot pass would settle these together with the chrome heights.
9. **Monitoring enum** values (0/1/2 → In/Auto/Off?) need one saved test set to confirm.

---

## 8. Sources

Live 12 manual (ableton.com, read 2026-12-07): [KS] live-keyboard-shortcuts · [LC] live-concepts · [BR] working-with-the-browser · [AV] arrangement-view · [CV] clip-view · [EM] editing-midi · [MX] mixing · [SV] session-view · [LCl] launching-clips · [GR] using-grooves · [TS] using-tuning-systems · [FS] first-steps — each at `https://www.ableton.com/en/live-manual/12/<slug>/`. The keys-and-scales page returned 404; scale facts come from [CV] and [EM].
Local, read-only: 330 `.als` sets in `~/Desktop/sound` (Jorik's own); Live 12.2.7 `Themes/*.ask` (role names and lightness only, §3.1); `aibleton/projects/12_bit_blues/build_als.py` (Jorik's own generator, structure only).
Repo: R1, R10, R14 (`claude/r14-identity-a985cd`), `src/io/als.zig`, `src/core/project.zig`, `src/ui/view.zig`, `docs/m5/layout.md`.

## 9. Hand-over

- **R19 / R20**: `workspace_schema.zig` is a neutral preset shape (area tree, sections, toggles, focus order, theme overrides + role map). Use the same shape for `fl.zon` / `protools.zon` so one loader serves all.
- **Importer work** (M-next): §4.4 ranks the gaps; `als_features.py` re-runs the sweep in 32 s for before/after numbers.
- **Writer work**: start from `rt_check.py`'s serialiser rules (§4.5).
