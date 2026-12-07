# 3DAW — Research & experiment threads

Each thread writes `docs/research/R<n>-<slug>.md` and, where it builds something,
`experiments/R<n>-<slug>/`. Its output fills the SPEC section(s) named below (D22).
Every thread must respect `docs/DECISIONS.md`; anything that contradicts a decision is written
as a **proposal**, not applied.

Report format (`docs/research/R<n>-*.md`):
1. Answer in 5 lines.  2. Findings with sources.  3. Options compared + recommendation.
4. Experiment: what was built, how to run it, measured result.  5. Proposed SPEC text.
6. Open questions / new decisions needed.

Hard rules for all threads: no decompiling proprietary software (D2); no copying third-party UI
art or trademarks (D6); every dependency gets its license checked against AGPL-3 (D4).

| ID  | Thread | Fills SPEC | Experiment |
|-----|--------|-----------|------------|
| R1  | Ableton Live 12 behaviour & layout study (clean-room): session/arrangement, browser, detail view, device chain, mixer, piano roll, automation/envelopes, key commands, animation timings. Where Live is weak (piano roll, automation, envelopes) and what Bitwig/FL/Logic/Reaper do better. | 5 | Annotated layout map with measured panel sizes/states (from screenshots/manual, not binaries) |
| R2  | Audacity codebase audit: module map, build on macOS arm64, what we keep for the prototype (codecs, effects DSP, spectrogram, undo), licenses, replacement order into Zig. | 3 | Audacity builds locally; list of extractable libs with C ABI boundaries |
| R3  | Zig realtime audio engine: CoreAudio I/O, RT thread rules (no alloc/locks), lock-free graph updates, PDC, sample-accurate automation, offline render. | 2 | Zig CoreAudio passthrough + sine/clip playback with measured round-trip latency and xrun count |
| R4  | UI stack: Zig-owned window + WebGPU (Dawn vs wgpu-native), transparency, text/fonts, widget tree, retained vs immediate mode, perf budget for 200-track timeline at 120 Hz. | 4 | Zig window with WebGPU drawing a scrolling 200-track timeline; frame-time numbers |
| R5  | Plugin hosting: JUCE as host lib behind a C shim callable from Zig, VST3/AU/CLAP, out-of-process sandboxing, embedding plugin editors in our window, native 3DAW plugin API design. | 8 | Zig app loads one VST3 + one AU + one CLAP and processes audio through them |
| R6  | Multiplayer: CRDT choice for the project model (Automerge, yrs, Loro …), realtime-parameter conflicts, presence, iroh from Zig (C FFI), media sync (iroh-blobs), join-by-ticket UX. | 9 | Two processes (then two machines) co-editing a toy project over iroh |
| R7  | FX suite DSP: FabFilter-class EQ feature set (dynamic, M/S, phase modes) + spectrogram, sidechain compressor, delay, shaper engine (volume/pan/filter/time-remap, tempo-synced lanes + device), pitch correction (pYIN + Rubber Band), goodizer chain; rack + node-view data model. | 6, 7 | One device (EQ or shaper) as Zig DSP with golden-audio test |
| R8  | MCP & automated testing: MCP server inside a realtime app (off the audio thread), tool/resource schema, UI-tree schema, input injection, screenshots, golden-audio diffing, UX workflow test runner, mod loading. | 10 | Minimal MCP server in Zig answering `get_ui_tree` / `click` / `screenshot` against R4's window |
| R9  | UX & motion research: design and transitions across audio apps (Live, Bitwig, FL, Logic, Reaper) and best-in-class non-audio tools; principles, motion durations/easings, density rules → tokens. | 5.9, 12 | Updated `design/tokens.json` + palette page demos |
| R10 | File formats & export: `.als` structure (XML) read/write, Live 12 export options (formats, bit depths, stems, MIDI), codec libs and licenses. | 11 | Parse a real `.als` and list tracks/clips/devices |
| R11 | Royalty-free sound libraries & licences: Freesound, Openverse, Pixabay (no audio API), others; source-plugin interface; ⌘K/browser results; licence record + credits file. | 14 | CLI searching Openverse (Freesound needs `FREESOUND_API_KEY`) and writing a credits file |
| R18 | Ableton Live 12 layout architecture, design palette and document model: every view/panel mapped onto D27 areas, theme roles → tokens, `.als` DOM vs core, gaps ranked over Jorik's 330 sets, `.als` round-trip and collaboration. | 5, 11 | `design/presets/live12.zon` (parses), feature sweep, byte-exact `.als` re-serialiser |

Launch order: all ten can start in parallel — they write to separate files.
Cross-thread dependencies: R8 uses R4's window; R7's rack model feeds R6's CRDT schema.
