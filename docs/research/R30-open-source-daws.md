# R30: What the best open-source DAWs and editors do better

Thread R30 · 2026-12-14 · branch `claude/r30-oss-daws` · decisions D2/D25/D180 (clean room), D3/D39 (Audacity
libraries), D4/D42 (AGPL-3.0-or-later), D66 (speak every DAW). Does not repeat R29 (plug-in stand-ins), R2
(Audacity library audit), R13/R26 (stretch) or R24 (web tools); it points to them where they overlap.

**Method.** Shallow clones of 13 repositories into the scratchpad (not built or run; deleted afterwards), read
at the files named below. Stars, licence and last push from the GitHub API on 2026-12-14. Release status from
2025–26 news (sources at the end). 3DAW state from `src/` (grep for each feature) and `docs/research/`.
Marks: **[code]** read in the repo, **[doc]** from the project's own docs/README, **[news]** from press.

## 1. Answer in six lines

1. **"Soundcraft" is SoundCraft** (`storytold/soundcraft`): a pure-Rust, MIT-OR-Apache-2.0, **clean-room Pro Tools
   reimplementation** with an MCP server, a CLI and a wasm build. Started 2026, about 4.8k stars, pre-alpha. It is the
   project closest to 3DAW's philosophy, and its code can be reused (permissive licence).
2. **openDAW** (AGPL-3.0-or-later, the same licence as 3DAW) is the richest source of *code we can take as is*: DAWproject
   I/O, a Matchering port, Auto-EQ, Groove Imprint, WebCLAP hosting, stem separation and audio-to-MIDI through pinned ONNX models.
3. **Ardour 9** remains the best-engineered open DAW. Region FX (plug-ins on single clips), arrangement sections,
   the Loudness Assistant, and a stretch layer that switches between Rubber Band, StaffPad and SoundTouch per use.
4. **Audacity 4** (Qt, Sept 2026) and its libraries still lead on repair and spectral tools: noise reduction,
   click removal, spectral selection. D39 already allows us to vendor them.
5. The biggest gaps against these projects are not engine work. They are **interchange (DAWproject)**, **analysis
   on import (tempo detect, stems, audio-to-MIDI)**, **clip FX**, **spectral repair** and **mastering helpers**.
6. 3DAW is already ahead on several things: the warp engine (R26 PGHI vs SoundCraft's WSOLA, openDAW's Signalsmith),
   the history DAG, MCP depth, `.als` round-trip, and AAF read.

## 2. Ranked table

Rank = how much 3DAW can learn or take from it (quality × relevance × licence fit), not general popularity.

| # | Project | Licence (3DAW can reuse code?) | Lang | Stars | Last push | Status | Why it ranks here |
|---|---|---|---|---:|---|---|---|
| 1 | **openDAW** | AGPL-3.0-or-later (**yes, as is**) | TS + Rust/wasm | 2,562 | 2026-12-14 | live web app, very active | Same licence; DAWproject, Matchering, Auto-EQ, grooves, WCLAP, ONNX tasks, Yjs collab |
| 2 | **Ardour 9.5** | GPL-2.0-or-later (**yes**) | C++ | 5,513 | 2026-12-14 | stable, 9.5 May 2026 | Region FX, sections, Loudness Assistant, stretch plumbing, cue clips, Lua, AAF/PT import |
| 3 | **SoundCraft** | MIT OR Apache-2.0 (**yes**) | Rust (egui, wgpu) | 4,796 | 2026-12-14 | pre-alpha, very active | Pro Tools workflow clean-room; CLI + MCP + inspect; parity metric; AAF hostile-input reader |
| 4 | **Audacity 4 / Tenacity** | GPL-2.0-or-later code, GPL-3 binaries (**yes**, D39) | C++ | 19,335 / 839 | 2026-12-14 / 12-05 | A4 stable Sept 2026; Tenacity active | Repair and spectral tools, loop-tempo estimator, Paulstretch, AutoDuck |
| 5 | **Zrythm 2** | AGPL-3.0-or-later + §7 trademark terms (**yes**, never the name/logo) | C++ (Qt/QML + JUCE) | 3,237 | 2026-11-30 | v2 rewrite in progress | Chord track + chord suggestion, loop tempo estimator, K-meter, true peak, fork-join graph |
| 6 | **Helio** | GPL-3.0 (**yes**) | C++ (JUCE) | 3,608 | 2026-11-18 | stable, active | Scale/temperament tools, chord constructor in the command palette, clip modifiers, built-in VCS |
| 7 | **LMMS 1.3** | GPL-2.0-or-later (**yes**) | C++ (Qt) | 10,829 | 2026-12-13 | 1.3.0-alpha.2 (Sept 2026) | 20+ native instruments; LOMM (OTT-style), SlicerT, Granular Pitch Shifter, Xpressive |
| 8 | **Bitwig DAWproject** (spec) | MIT (**yes**) | XML schema | 1,066 | 2025-07 | spec stable | The only open cross-DAW project format with real adoption |
| 9 | **Giada** | GPL-3.0 (**yes**) | C++ (FLTK) | 2,143 | 2026-12-14 | stable | Live looper; MIDI "lightning" LED feedback to controllers |
| 10 | **Hydrogen** | GPL-2.0-or-later (**yes**) | C++ (Qt) | 1,374 | 2026-12-13 | stable | Drum machine: humanize, swing, online kit importer, LilyPond export |
| 11 | **Carla** | GPL-2.0-or-later (**yes**) | C++ / Python | 2,220 | 2026-11-12 | maintenance | Plug-in bridges (out-of-process, other arch); patchbay; OSC remote |
| 12 | **Qtractor** | GPL-2.0-or-later (**yes**) | C++ (Qt) | 612 | 2026-12-14 | stable | Take-range comping form; Rubber Band + own WSOLA per clip |
| 13 | **GridSound** | AGPL-3.0 (**yes**) | JS | 1,907 | 2026-12-07 | active | Web DAW; slicer; simple, friendly UI |
| 14 | **MusE** | GPL-2.0-or-later (**yes**) | C++ (Qt) | 825 | 2026-12-13 | maintenance | Classic MIDI sequencer, event list, score |
| 15 | **Rosegarden** | GPL-2.0-or-later (**yes**) | C++ (Qt) | (SourceForge) | 2026 | stable | Notation-first sequencer (not cloned) |
| — | Also seen: BespokeSynth (GPL-3, 4.8k★, modular live-patching), ossia score (GPL-3, 2.1k★, intermedia sequencer), Tracktion Engine (GPL-3/commercial, 1.5k★), Stargate (GPL-3, last push 2025-04), Radium (GPL-2, tracker-DAW), Furnace (GPL-2+, 4k★, chiptune tracker), Sonic Visualiser (GPL-2+, analysis), Mixxx (GPL-2+, DJ), Meadowlark (AGPL-3, stalled 2025), AudioMass (web editor), Signal (MIT, web MIDI editor), waveform-playlist (MIT, web multitrack editor), Audacium (archived 2023) | | | | | | |

**Licence note.** All projects above are GPL-compatible with 3DAW's AGPL-3.0-or-later. GPL-2.0-*only* code would not
be, and none of the interesting files are GPL-2.0-only (checked file headers: Hydrogen, MusE, Qtractor, LMMS, Carla are
"or later"). **Zrythm**'s per-file `LicenseRef-ZrythmLicense` is AGPL-3.0-or-later plus a §7 trademark term: reuse is
fine; we must not use the name or logo. **openDAW's Matchering crate is GPL-3.0** (combinable under AGPL §13; the
ported files keep their notice). Using GPL code ties the combined binary to GPL-3/AGPL-3 terms, which is already true
for 3DAW (D42). Closed tools (Waveform Free, Soundtrap, BandLab, Audiotool) are out of scope.

## 3. Per-project findings

### 3.1 openDAW (andremichelle/openDAW) — AGPL-3.0-or-later, reuse as is

- **Architecture [code].** A typed "box graph" (`packages/lib/box`) is the project model: records with addressable fields,
  pointer fields as edges, transactional undo; a code generator (`lib-box-forge`) writes both the TS classes and a Rust
  registry for the wasm engine. Devices are 27 position-independent wasm side modules of about 2 KB each, linked into
  `engine.wasm` through `call_indirect`. This is the same idea as 3DAW's flat addressable parameters (D51) and CLAP+ext
  (D41), done for the browser.
- **DAWproject read/write** (`packages/lib/dawproject`, about 1k lines TS) plus `plans/dawproject-overhaul.md`. **[code]**
- **Matchering (reference mastering)**, ported from Python to Rust/wasm (`crates/matchering`, GPL-3.0): level match by
  mid/side RMS over the loudest 15 s pieces, frequency match by FIR, level correction, limiter. It sits as a "Mastering"
  button on the output strip, and the project then always plays mastered. **[code + plan]**
- **Auto-EQ** (`packages/studio/core/src/AutoEq.ts`): spectrum per 1/6 octave against a pink reference with optional tilt,
  least-squares fit of two shelves and three bells to the gain-neutral difference, clamped to gentle gains. Re-analysis
  converges to no change. It has convergence and quality tests. **[code]** This is a clean, small "sound-goodizer"
  (D19) ingredient.
- **Groove Imprint** (`plans/groove-imprint.md`): extracts a groove from a note region *or from the transients of an audio
  region*, as per-1/16 offsets. Applies it as a monotonic piecewise-linear time warp. Amount is 0–100 %, with values
  below 50 % giving the inverse. Grooves stack. **[plan]**
- **ML on import** (`lib-inference`, `assets.opendaw.studio/models/`): htdemucs v4 stem separation (MIT, 304 MB ONNX),
  Spotify Basic Pitch audio-to-MIDI (Apache-2.0, 230 KB), tempo-cnn. Models are fetched on demand and **SHA-256-pinned**;
  only the licence and `meta.json` files are in the repo. **[code + doc]**
- **WebCLAP (WCLAP)**: hosts CLAP plug-ins compiled to wasm32 in the browser, with a webview GUI, state, automation and
  OPFS caching (`plans/webclap.md`, branch status "not production ready"). **[plan]** This is the only route by which
  3DAW's web build (R24) could ever host third-party plug-ins.
- **Time-stretch**: a `no_std` Rust port of Signalsmith Stretch, tested against the C++ original. Their
  `plans/enhance-stretcher.md` concludes "the playback system cannot be better than the detected transients" and adds
  editable transients with a labelled-transient test set. **[code + plan]**
- Also: live collaboration through Yjs plus deterministic conflict reconciliation (`docs/live-collab-*.md`), ripple delete,
  overlapping-regions preference (clip / push to the track below), a scale matrix, Euclid, chord keys, spotlight
  search, an autotune device, and an AGENTS.md that asks AI contributors to document their process in `/plans`.
- **Quality**: small focused files, a test beside nearly every core module, plan docs per feature. Good to port from.

### 3.2 Ardour 9.x (Ardour/ardour) — GPL-2.0-or-later, reuse allowed

- **Region FX** (`libs/ardour/region_fx_plugin.cc`, 1.5k lines): plug-ins on a single region, with automation in region
  time, rendered on read. **[code]** Live has no clip FX; Pro Tools has Clip Effects. This is a "beyond Live" feature that
  fits D66 (PT import needs it anyway).
- **Arrangement sections** (`gtk2_ardour/editor_sections.cc`): named sections in a sidebar list. Dragging a row moves
  that part of the song across all tracks with its automation, and sections can be copied or deleted. 3DAW already moves ranges with
  automation (D151); the *named, reorderable list* is what is missing.
- **Loudness Assistant** (`gtk2_ardour/loudness_settings.cc`, `loudness_dialog.cc`): one click measures integrated LUFS, true
  peak and range, then applies a gain to the master to hit a preset. The factory presets cover EBU R128 −23, Spotify,
  YouTube, Amazon, Deezer and others, with tolerance windows. **[code]**
- **Stretch plumbing**: Rubber Band realtime for cue clips (`triggerbox.cc`: per-clip Crisp/Mixed/Smooth),
  Rubber Band offline (`rb_effect.cc`), StaffPad (`sp_stretch.cc`, 2025, the same library as Audacity's
  `lib-time-and-pitch`), SoundTouch (`st_stretch.cc`). 3DAW's R26 engine is ahead on quality; Ardour's *per-clip choice
  of character* is the UI lesson, and 3DAW already has it as Live's modes.
- **9.0 (Nov 2025) / 9.5 (May 2026) [news]**: pianoroll windows with MIDI automation, clip recording into cue slots (looper),
  a perceptual analyzer that **overlays several tracks' spectra**, chord editing and ghost notes, and a community MCP
  server. Multi-touch on Linux/Windows.
- **Lua** everywhere: 181 scripts in `share/scripts` (DSP, editor actions, session hooks). 3DAW's MCP covers the
  "script the app" need; Ardour's *user action scripts bound to keys* is the part we lack.
- Vendored: `libs/aaf` (LibAAF, already used by 3DAW's R20), `ptformat`, `qm-dsp`, `vamp-pyin`, `zita-convolver`,
  `zita-resampler`, `libltc` (timecode). All GPL/LGPL and usable.
- **Quality**: dense, very mature C++. Deep threading and real-time care, but tied to its own `pbd`/`temporal` libraries, so
  porting is hard. Read for behaviour, port small pieces.

### 3.3 SoundCraft (storytold/soundcraft) — MIT OR Apache-2.0, reuse allowed

- **What it is [doc]**: "a clean-room reimplementation" of the Pro Tools workflow in pure Rust. It has an Edit and a Mix window, 4 edit modes,
  the tool set, playlists with comping lanes, clip gain lines, VCAs, routing folders, Write/Touch/Latch/Trim automation, AudioSuite
  (any processor offline), surround up to 9.1.6 plus Ambisonics, a video track, a score editor, CLAP/VST3/AU hosting and a wasm build.
  158k lines of Rust, about 61k of them in the egui UI.
- **Agent surface [doc + code]**: every action is a command with an id and JSON params, reachable from menus, keys, the CLI,
  a JSON control port and **MCP**. `session.inspect` returns the state plus the last undo/redo labels so an agent can diff
  before and after. `soundcraft-cli run --demo --cmd … --bounce mix.wav` runs headless, and MCP can be sandboxed to read and
  write roots. `SOUNDCRAFT_NO_PREFS=1` exists for agent test runs (the same rule as 3DAW's "never touch prefs").
- **Parity metric [doc]**: `cargo xtask parity` measures **482/512 Pro Tools menu leaves (94.1 %)** and gives readiness
  per audience, with agent-hour estimates. 3DAW has no such number for Live, FL or PT (D66).
- **AAF reader** (`crates/interchange/src/aaf.rs`) is strict and read-only, and it treats the file as **hostile input**: every walk
  is bounded, with caps on directory size, streams, objects and chain depth, cycle detection, and locator paths confined to the AAF's
  folder. Provenance is noted per file ("learned by reading pyaaf2 (MIT); no code copied"). 3DAW's `io/aaf.zig` (1.85k
  lines) should be checked against the same list of bounds.
- **Session Audio Health**: a report of missing or offline media, sample-rate mismatches and clip bounds across all
  playlists, with fixes suggested. It complements D120 (missing media).
- **Logging**: the RT thread never logs. The first record is kept without allocating, the rest are counted, and the UI thread
  writes them. The previous log is rotated so a crash's log survives.
- **Weaker than 3DAW**: elastic audio is **offline WSOLA** (`crates/dsp/src/offline.rs`), rendered to a new source.
  Fixed 512-sample block, default devices only. No `.als`, no collab, no history DAG.
- **Quality**: clean layering (no UI types below `ui-egui`), many named tests, provenance notes in file headers. It is
  pre-alpha, so behaviour is not proven in real sessions.

### 3.4 Audacity 4 and Tenacity — GPL (code GPL-2.0-or-later), D39 vendoring applies

- Audacity 4.0 (Sept 2026, Qt 6) adds a new clip model, an envelope tool, workspaces, `.aup4`, and spectral selection in the
  spectrogram. Time tracks, MIDI, mixer, macros, scripting, Vamp and LADSPA are dropped for now. **[news]**
- Libraries worth reading (`tenacity/libraries`, same lineage): `lib-time-frequency-selection` (a rectangle in time ×
  frequency that effects then respect), `lib-music-information-retrieval` (loop tempo / meter detection, also published
  standalone as `loop-tempo-estimator` GPL-2.0-or-later and used by Zrythm), `lib-builtin-effects`. **[code]**
- Effects 3DAW lacks (`src/effects`): **Noise Reduction** (profile-based spectral gating), **Click Removal**, **Paulstretch**,
  **AutoDuck** (duck one track under another, a one-shot sidechain), **Find Clipping**, **Contrast** (foreground/background
  loudness check), **Repair**, and LUFS **Loudness** normalise (3DAW has a normalise toggle at render). **[code]**
- Tenacity adds little beyond Audacity 3 (build system, themes). Audacium is archived. Take from Audacity upstream only.

### 3.5 Zrythm 2 (zrythm/zrythm) — AGPL-3.0-or-later + trademark term

- `src/dsp/chord_suggestion.*`, `chord_preset.*`, `musical_scale.*`: a chord track, chord pads and **next-chord
  suggestions** by category flags. **[code]**
- `loop_tempo_estimator.*` (wraps the Audacity-derived library: estimates BPM if the audio looks like a loop and skips audio
  longer than about a minute). **[code]**
- `kmeter_dsp`, `true_peak_dsp`, `peak_fall_smooth`, `ditherer`, `fork_join_executor`, `graph_pruner` (removes dead
  graph branches), `port_observation_cache`. **[code]** Most of these are well covered by 3DAW's meters; the graph pruner is
  a perf idea for big sets.
- Mid-rewrite (Qt/QML + JUCE). The design is modern; the app is not release-ready. Learn from it, don't depend on it.

### 3.6 Helio (helio-fm/helio-sequencer) — GPL-3.0

- **Command palette as a music tool [code]**: `CommandPaletteChordConstructor`: type a chord name and it is inserted at the
  cursor; there are also project lists, a note-move menu and timeline events. 3DAW's Shift+Space (D80) searches; it does not *compose*.
- **Rescale preview** (`RescalePreviewTool`): pick a target scale and hear the selection rescaled before applying it.
  **Clip modifiers** (`Modifiers/`: arpeggiation, refactoring, tuning): non-destructive generators on a clip.
- **Temperaments and microtonal scales** as first-class settings. This pairs with R26's microtonal-safe warp.
- **VCS** (`Source/Core/VCS`): git-like revisions, diffs and stashes of a project. 3DAW's R27 DAG already goes further.

### 3.7 LMMS 1.3 (LMMS/lmms) — GPL-2.0-or-later

- 47 plug-ins **[code]**. The ones worth studying: **LOMM** (Lost Robot, 2023: an upward/downward multiband compressor in
  the "OTT" style, 3 bands, with depth/time/upward/downward controls), **SlicerT** (slices a loop at transients and plays the slices from
  MIDI, like Live's "Slice to new MIDI track"), **Granular Pitch Shifter**, **Xpressive** (a synth defined by typed
  expressions), **Vectorscope**, **Dispersion**, **Slew Distortion**, the "FreeBoy/Nes/Sid/OpulenZ" chip instruments,
  and ZynAddSubFX embedded.
- 1.3.0-alpha.2 (Sept 2026) after a long freeze **[news]**. The UI and workflow are dated; the instruments are the value.

### 3.8 Others in brief

- **DAWproject (bitwig/dawproject, MIT)**: open XML+ZIP project format with tracks, clips, audio/MIDI, automation and devices (with
  plug-in state blobs), read and written by Bitwig, Studio One, Cubase 14+, openDAW and others. A single importer/exporter
  reaches several DAWs that `.als`, `.flp` and AAF do not.
- **Giada (GPL-3)**: a looper. `midiLightningEmitter` sends clip state to controller LEDs. The engine uses Rubber Band per channel.
- **Hydrogen (GPL-2+)**: humanize (velocity/time), swing, an online sound-library importer, LilyPond score export, an OSC server.
- **Carla (GPL-2+)**: plug-in *bridges* (a plug-in runs in a separate process, even another architecture, with shared-memory
  audio) and a patchbay. Relevant to D46's crash isolation. 3DAW already moves crashing plug-ins out of process.
- **Qtractor (GPL-2+)**: a take-range form (pick takes by loop cycle) and a home-grown WSOLA beside Rubber Band.
- **GridSound (AGPL-3)**: a simple, friendly web DAW. Its slicer and the "everything on one screen" UI are what stand out.
- **MusE, Rosegarden (GPL-2+)**: mature MIDI and notation. Event-list editing and score are the reference if 3DAW ever adds notation.

## 4. Where 3DAW already leads, and where it trails

| Area | 3DAW now (`src/`) | Best open project | Verdict |
|---|---|---|---|
| Warp / stretch | R26 two-resolution PGHI (`dsp/stretch_r26.zig`), Live modes | openDAW Signalsmith port; Ardour Rubber Band; SoundCraft WSOLA | **3DAW leads.** Take openDAW's editable transients and labelled-transient test set |
| Undo / history | R27 DAG, forks, crash log (D127–D138) | Helio VCS; SoundCraft COW undo | **3DAW leads** |
| Agent / MCP | MCP in every instance, UI tree, input injection | SoundCraft CLI + JSON + MCP + `inspect`; Ardour 9.5 MCP (community) | Even. Borrow `inspect` diffs and the headless `--cmd … --bounce` CLI |
| DAW interchange | `.als` read/write, AAF read, `.mid` | openDAW/Bitwig **DAWproject**; Ardour PT import (ptformat) | **Gap: DAWproject** |
| Analysis on import | none (no tempo detection, stems or audio-to-MIDI) | openDAW ONNX tasks; Zrythm/Audacity loop tempo | **Gap** |
| Clip FX | none | Ardour Region FX; SoundCraft clip effects | **Gap** (needed for PT import too) |
| Repair / spectral | spectrogram view modes (D49), no spectral edit | Audacity noise reduction, click removal, spectral selection | **Gap** |
| Mastering helpers | limiter, LUFS + true peak meters, render normalise | Ardour Loudness Assistant; openDAW Matchering + Auto-EQ | **Gap** (cheap to close) |
| Grooves | project-level groove field, no per-clip groove (`ui/clip_view_ui.zig:645`) | openDAW Groove Imprint (from audio too) | **Gap** |
| Harmony tools | chord detection bits, pattern library | Zrythm chord track + suggestion; Helio rescale + chord constructor | Gap, moderate |
| Mixer depth | sends, groups, PDC, sidechain | SoundCraft/Ardour VCAs, routing folders | Gap: **VCA** (also PT import) |
| Web build | wasm DAW with native FX (R24) | openDAW WCLAP plug-ins in browser | Gap, long-term |

## 5. Top 10: adopt / adapt / improve

Effort is in agent-days of focused work, with a test and an experiment each (D22). "Reuse" means the code may be copied
with attribution under GPL-compatible terms; "clean-room" means re-implementing from the spec or behaviour.

| # | What | Verb | From | 3DAW area | Effort | Licence route |
|---|---|---|---|---|---|---|
| 1 | **DAWproject import + export** (tracks, clips, MIDI, automation, tempo, device state as blobs; native devices mapped like `.als`) | Adopt | Bitwig spec (MIT); openDAW `lib-dawproject` as a reference reader | `src/io/` (new `dawproject.zig`), D66/D71 exchange order | 4–6 d | Spec + XSD are MIT: implement in Zig from the spec; openDAW's TS (AGPL) may be ported where useful |
| 2 | **Loudness Assistant + streaming targets** in the Render dialog and on Main: measure, then one-click gain to a preset (−14 Spotify/YouTube, −23 EBU …, true-peak ceiling) | Adapt | Ardour `loudness_settings.cc` | `ui/render_ui.zig`, `ui/main_meter_ui.zig`, `dsp/loudness.zig` (exists) | 1–2 d | Clean-room (preset numbers are public platform targets); our meters already exist |
| 3 | **Find a clip's tempo on import** (loop BPM + confidence → set warp markers / project tempo) | Adopt | Audacity `lib-music-information-retrieval` / `loop-tempo-estimator`; Zrythm's wrapper | `dsp/` + warp (R13/R26) + browser import | 1–2 d | Reuse: already whitelisted "KEEP (later)" in R2/D39 (GPL-2.0-or-later). Port to Zig or vendor the C++ |
| 4 | **Clip FX** (an insert chain per clip, automation in clip time, rendered on read; freeze per clip) | Adapt + improve | Ardour Region FX; SoundCraft clip effects | `engine/graph.zig`, `core/schema.zig`, collab schema, AAF/PT import | 6–10 d | Clean-room design; Ardour's GPL code can be read. Improve: clip FX use the same rack/node view as tracks (D12) |
| 5 | **Reference mastering + Auto-EQ** as a Main-strip "Master to reference" panel, and as the engine of the D19 sound-goodizer | Adopt | openDAW `crates/matchering` (GPL-3 port of Matchering) and `AutoEq.ts` (AGPL) | `dsp/` (EQ v2, limiter), Main strip UI, R29 Ozone stand-in | 3–4 d | Reuse: port both to Zig with notices kept (GPL-3 / AGPL-3) |
| 6 | **Spectral repair**: time×frequency selection on the spectrogram view, then noise reduction (learned profile), click removal and spectral delete/attenuate inside it | Adapt | Audacity `lib-time-frequency-selection`, `NoiseReduction`, `ClickRemoval` | `ui/analysis_ui.zig` / clip view modes (D49), `dsp/` offline ops | 6–8 d | Reuse via D39 (vendored GPL libs) for v1, Zig rewrite later, like D18 |
| 7 | **Stems and audio-to-MIDI on any clip** (split to 4 stems; "Convert to MIDI" melody/chords) | Adapt + improve | openDAW lib-inference task design (pinned SHA, on-demand download); htdemucs (MIT), Basic Pitch (Apache-2.0) | `dsp/models`, clip context menu, browser | Basic Pitch 2–3 d (hand-written Zig inference like SwiftF0, 230 KB model); Demucs 5–8 d (needs a runtime: ONNX Runtime C API, MIT, or Core ML) | Model weights MIT/Apache; code our own. Improve on openDAW: native speed, no browser memory cap |
| 8 | **Groove Imprint**: extract a groove from MIDI *or audio transients*, apply per clip, stackable, amount past 0 % inverts | Adopt | openDAW `plans/groove-imprint.md`, `region-grooves.md` | `core/` clip schema, `ui/clip_view_ui.zig` groove row, `.als` groove pool mapping | 2–3 d | Reuse (AGPL, same licence) or clean-room from the plan |
| 9 | **Headless CLI + `inspect` diffs + parity score**: `3daw run --project … --cmd … --render out.wav`; `session.inspect` with last undo/redo labels; an automated "Live menu leaf coverage %" (and FL/PT) per D66 | Adapt | SoundCraft `soundcraft-cli`, `docs/control-protocol.md`, `xtask parity` | `src/mcp/`, `app/main.zig`, `docs/testing` | 2–3 d | Clean-room (MIT allows reuse, but this is mostly our own MCP plumbing) |
| 10 | **Harmony helpers**: chord constructor and "rescale selection" inside Shift+Space, a chord track with next-chord suggestions, arpeggiate as a non-destructive clip modifier | Adapt | Helio (GPL-3) palette + modifiers; Zrythm chord suggestion (AGPL) | `ui/palette.zig`, piano roll (D30/D93), `core/` | 4–6 d | Reuse allowed (GPL-3/AGPL); clean-room is simpler given our palette code |

**Next in line (not top 10):** VCA faders and routing folders (needed for PT/AAF import; SoundCraft, Ardour), named
arrangement sections list (Ardour), editable transients + labelled transient test set for warp (openDAW), AAF hostile-input
bounds review against SoundCraft's list, Session Audio Health report (SoundCraft), multi-track spectrum overlay in the EQ
analyser (Ardour 9 analyzer; pairs with D175/D176), AutoDuck one-shot sidechain (Audacity), OTT-style LOMM multiband device
(LMMS, GPL-2+), Slice-to-MIDI (LMMS SlicerT), controller LED feedback for clip state (Giada; relates to D48), WCLAP in the
web build (openDAW, long-term), RT-safe logger (SoundCraft).

**Not recommended:** Lua scripting (MCP and the CLAP SDK cover it), LV2/Carla bridges (D11), Paulstretch (a novelty; our
stretch handles extremes poorly by design, so it could live as an offline effect later), Zrythm's Qt/QML stack.

## 6. Questions for Jorik

1. **DAWproject**: add it to the exchange order (D71: `.als` → FL → AAF)? Recommendation: put it **after `.als` write-back and
   before FL**, because one format reaches Bitwig, Studio One, Cubase and openDAW at once.
2. **ML on import**: may 3DAW download model weights on demand (Demucs about 300 MB, SHA-pinned, from a URL we host), or must
   everything ship in the app? Basic Pitch (230 KB) can ship either way.
3. **Reusing GPL-3 code from openDAW** (Matchering port) and Audacity (repair effects): fine under D4/D39, or do you prefer
   clean-room Zig only, as for the EQ and reverb?
4. **Clip FX**: does Live-faithfulness (D122) allow a feature Live lacks in the default workspace, or should it appear only in
   the Edit + Mix (Pro Tools-style) preset?
5. **SoundCraft** is very close to 3DAW's own approach (clean-room PT, MCP, wasm). Watch it only, or reach out to its authors
   about sharing interchange code (AAF, DAWproject) under MIT?

## Sources

- Repos read (shallow clones, 2026-12-14): github.com/andremichelle/openDAW, Ardour/ardour, storytold/soundcraft,
  tenacityteam/tenacity, zrythm/zrythm, helio-fm/helio-sequencer, LMMS/lmms, monocasual/giada, hydrogen-music/hydrogen,
  falkTX/Carla, rncbc/qtractor, muse-sequencer/muse, gridsound/daw. Metadata via the GitHub API for those plus
  bitwig/dawproject, BespokeSynth, ossia/score, Tracktion/tracktion_engine, stargatedaw/stargate, kmatheussen/radium,
  tildearrow/furnace, sonic-visualiser, mixxxdj/mixxx, MeadowlarkDAW/Meadowlark, ryohey/signal, naomiaro/waveform-playlist,
  pkalogiros/AudioMass, Audacium/audacium.
- Ardour 9.0 / 9.5 release notes: https://ardour.org/whatsnew-9.html, https://ardour.org/whatsnew.html,
  https://phoronix.com/news/ardour-9.0-daw
- Audacity 4.0: https://phoronix.com/news/Audacity-4.0-Released, https://www.omgubuntu.co.uk/2026/09/audacity-4-released,
  https://cdm.link/audacity-4-and-tenacity-too/
- LMMS 1.3.0-alpha.2: https://github.com/LMMS/lmms/releases
- SoundCraft listing: https://alternativeto.net/software/soundcraft/about/
- Rankings (low weight, affiliate sites): https://www.musicianwave.com/best-daws-for-linux-free-paid/,
  https://itsfoss.com/best-daw-linux
