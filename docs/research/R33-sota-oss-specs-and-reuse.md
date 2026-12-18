# R33: Full Spec Benchmark of SOTA Open-Source DAWs & Code-Reuse Architecture Evaluation

Thread R33 · 2026-12-17 · pure research (no code modified, no builds run) · builds on [R2](R2-audacity-audit.md), [R29](R29-plugin-standins.md), [R30](R30-open-source-daws.md) · relevant decisions: `D2`, `D4`, `D7`, `D9`, `D12`–`D15`, `D25`, `D27`, `D37`–`D42`, `D46`–`D48`, `D66`, `D71`, `D122`, `D127`–`D139`, `D180`–`D184`.

---

## 1. Executive Summary

1. **3DAW is already far past a prototype.** A direct audit of `src/` shows **~210,000 lines of original code across 352 files** with zero Zig package dependencies. It already outperforms every open-source DAW on **live P2P CRDT multiplayer** (`Loro` + `iroh`), **branching content-addressed undo/history** (BLAKE3 op-DAG with 3-way merge), **built-in comptime MCP automation**, **multi-band PGHI audio warping** (`R26`), **`.als` read + template write-back**, **120 fps WebGPU UI + WASM build**, and **17 native DSP/instrument devices that also export as CLAP/VST3/AU**.
2. **Where mature SOTA open-source DAWs still lead** are specific, well-bounded production features: **playback disk streaming** (today 3DAW loads clips into RAM), **tempo/time-signature maps**, **multi-channel/surround & stereo recording**, **external MIDI output & clock/LTC sync**, **hardware control surfaces (MCU/OSC/Push/Launchpad)**, **VCAs**, **arbitrary audio node graphs (`D12`) & per-clip FX (`D184`)**, **spectral repair & auto-tempo/ML import**, **stock synth/SFZ/convolution/character-FX breadth**, **DAWproject / `.flp` / `.ptx` interchange**, **video/Blender sync**, and **Windows desktop parity**.
3. **Equal evaluation of the three architectural reuse paths**:
   - **Path A — Keep 3DAW's Zig + WebGPU + Loro + MCP core and adopt/shim/port OSS modules & CLAP packs (Recommended):** Preserves 100% of 3DAW's differentiators while closing ~60–70% of the feature gap quickly via AGPL-compatible C/C++ libraries (`libremidi`, `miniaudio`, `liblo`, `libartnet`, `libltc`, `sfizz`, `zita-convolver`, `libptformat`, Audacity wx-free DSP/MIR), direct Zig ports (`openDAW` DAWproject/Matchering/Auto-EQ/Grooves, `Airwindows`, `SoundCraft` utilities, `Spectral Compressor`), and curated GPL-3/LGPL-3 CLAP packs (`Surge XT`, `Odin 2`, `Dexed`, `Cardinal`, `LSP`, `ChowDSP`). Only 5 core engine gaps need bespoke Zig work.
   - **Path B — Wrap a mature headless OSS DAW engine (`Tracktion Engine` GPL-3 or `libardour` GPL-2+) under 3DAW's UI:** Gives instant disk streaming, tempo maps, multi-channel, and Windows/Linux I/O, **but fatally collides with `D7` (Zig engine), `D14`/`D38` (Loro CRDT live multiplayer), `D127` (R27 op-DAG), `R24` (WASM web build), `R26` (PGHI warp), and 3DAW's 18 native devices.** Writing a bi-directional C ABI reconciler between Loro CRDT and `juce::ValueTree` or `libardour::Session` costs *more* than finishing the remaining ~20% of 3DAW's own Zig engine.
   - **Path C — Fork a complete mature OSS DAW app (`Ardour 9.5`, `Zrythm 2`, `openDAW`, `LMMS 1.3`, `Audacity 4`) and enhance it:** Throwing away 210k LOC of working app to inherit GTK2/Cairo (`Ardour`), an unfinished C++23/Qt6 rewrite (`Zrythm 2`), or a browser sandbox with no desktop VST3/AU/CoreAudio (`openDAW`). Only viable if Jorik wanted to abandon multiplayer, WebGPU, Blender-areas, Alchemy/3MAGIC, and MCP-native architecture altogether.

---

## 2. Reality Check: What 3DAW Already Has Implemented (`src/` Audit)

`docs/SPEC.md` is still v0.1 (from 2026-12-05). A factual audit of `src/` (as of commit `4c96dea`) establishes the true baseline before comparing against external projects:

| Subsystem | Implemented Today (`src/`) | Stubbed / Missing Today |
|---|---|---|
| **Audio I/O & Engine** | Direct macOS CoreAudio HAL (`engine/ca.zig`), private aggregate device + drift comp, 32–2048 buffers, 16-ch input mask, 44.1–192 kHz, Kaiser-sinc SRC (`engine/src.zig`), macOS `os_workgroup` parallel scheduler (`engine/par.zig`), graph-wide per-edge PDC (`engine/graph.zig`), Linux PipeWire/ALSA (`platform/`), Web `AudioWorklet` (`web/`), Ableton Link 4.1.1 (`link/`). | **Windows audio** (`platform/wasapi.zig` stub); **Linux multi-device** enumeration & parallel workers (`ParStub`); **Playback disk streaming** (`io/media.zig` loads all clips into RAM; only recording & offline export stream to disk); **Multi-channel/surround** (stereo-only engine, mono 1-ch track recording). |
| **Mixer & Routing** | Up to 256 tracks, 64 buses, nested folder groups (`core/tracks.zig`), returns, Main, 12 pre/post sends, A/B crossfader, external sidechain (Comp, EQ dyn, Env Follower), per-track stereo Width, wide Main meter (Peak+RMS+Hold+GR), full BS.1770-4 LUFS/LRA/4× True Peak, Goniometer, Phase Correlation, Spectrum/Spectrogram (`dsp/analysis.zig`, `loudness.zig`). | **VCA faders**; **Selectable pan laws** (fixed +3 dB Live law); **Arbitrary audio Rack Node Graph (`D12`)** (DSP is serial chain per track; `ui/magic/` is a visual MIDI-flow grid only). |
| **MIDI & Control** | MIDI 1.0 + full **MPE** (round-robin ch 1–15, 8-pt per-note pitch/pressure/slide curves), macOS CoreMIDI + Linux ALSA seq input, Capture MIDI, rich Piano Roll (ghost notes, multi-track overlay, chance, vel range, scales, chord stamp, strum/arp/humanize/quantize/legato/reverse), 64-step sequencer + ZON pattern library, Live MIDI Pitcher/NoteLength. | **External MIDI output**; **MIDI 2.0 (UMP/MIDI-CI)**; **MIDI Clock / MTC / MMC / SysEx** (`>= 0xF8` dropped); **Hardware control surfaces** (MCU, HUI, OSC, Push 2, Launchpad, MIDI learn); **DMX / Art-Net / ILDA lighting (`D48`)**. |
| **Timeline & Editing** | Arrangement + full Session View (256 scenes, follow actions, quantised launch, capture to arrangement), linked clips, take lanes/playlists & comping (64 lanes), clip fades/crossfades, clip gain envelopes, 7 warp modes incl. R26 multi-band PGHI (`complex_pro_hq`), Grid/Slip/Shuffle (ripple) modes, locators, Consolidate (`⌘J`), Freeze/Flatten, Bounce-in-place. | **Tempo & time-signature maps** (single project BPM & meter); **Arbitrary per-clip FX chains (`D184`)** (only clip-pinned Shaper lanes exist); **Named arrangement sections** sidebar; **Per-clip grooves** (`ui/clip_view_ui.zig` has project-level groove only). |
| **Automation & Mod** | Read / Touch / Latch recording (`app/autorec.zig`), 4 curve shapes (`curve`, `s_curve`, `step`, `hold`), Follow Clips, Bitwig-style modulators (LFO, Env Follower, Random, Macro) routed to any `ParamAddr` on 32-sample grid, Shaper curve-input routing. | **Write & Trim automation modes**; **Automation items** (pooled/loopable automation clips). |
| **Built-in Instruments & FX (18 total)** | **4 instruments:** `sampler` (32v, 256 zones, MPE, 7 filters), `drums` (128-pad rack), `specimen` (generative morph/DNA/Lab synth), `fm` (4-op 11-algo). **8 FX:** 24-band Pro-Q-class `eq` (zero/natural/linear phase + dynamic + collision), 10-target `shaper`, `compressor`, `limiter`, 3-band LR4 `multiband`, `delay`, 4× OS `saturator`, 16-line FDN `reverb`. **1 Pitch:** `tune` (pYIN + hand-written Zig SwiftF0 CNN + PSOLA + offline note editor). **5 Analyzers:** `scope`, `correlation`, `spectrum`, `loudness`, `width`. | **Wavetable/subtractive flagship synth**; **SFZ/SF2 acoustic multisampler**; **Convolution (IR) reverb**; **Spectral repair** (de-noise, de-click, spectral selection); **Reference mastering / Auto-EQ / Resonance suppressor (`D176`)**; **OTT-style multiband**; **Analog/tape character suite**; **ML import tools** (tempo detect, stems, audio-to-MIDI). |
| **Plug-in Hosting** | Native Zig **CLAP 1.2** host (macOS/Linux), JUCE 9.0.6 C++ shim for **VST3/AU** (macOS), out-of-process **crash-isolating sandbox** (`plughost.zig`, shm + semaphores) + metadata-first scanner + blocklist, Cocoa/X11 native editors, missing-plugin preservation, **17 native devices exported as CLAP/VST3/AU** (`src/fxplug/`). | **Windows plug-in host & editors**; **Linux JUCE VST3 shim build**; **LV2 / ARA** (LV2 out of scope per `D11`); **WebCLAP** in WASM build. |
| **Interchange, Media & Platform** | Native `.3daw/` folder, **`.als` read + template write-back**, clean-room **AMWA AAF v1.1 read + write**, SMF MIDI 0/1, clean-room **WAV/AIFF/FLAC/MP3** export with dither & BS.1770 LUFS target, missing-media hash/search relink, Openverse + Freesound + licence credits, **Loro 1.20 + iroh 1.6 collab**, **R27 BLAKE3 op-DAG history + 3-way merge**, crash recovery, **MCP server**, **WASM+WebGPU web build**. | **DAWproject (`D181`)**; **`.flp` (`D71`)**; **Pro Tools `.ptx`**; **Video track / SMPTE / Blender bridge (`D47`)**; **User action scripting**; **Windows desktop app** (`app/build_part.zig` skips `3daw.exe`); **Linux `libcollab` cross-build**. |

*Note on `D3`/`D39` (Audacity):* `third_party/audacity/` was never vendored — 3DAW ended up implementing its entire core engine and DSP natively in Zig.

---

## 3. Complete SOTA Open-Source DAW Spec Matrix

Benchmarked against the most developed open-source DAWs, headless DAW engines, and specialized sequencing/hosting tools as of late 2026:

- **Ardour 9.5** (GPL-2.0-or-later, C++ + GTK2-derived) — most complete traditional pro recording/mixing/post DAW.
- **Tracktion Engine** (GPL-3.0 / commercial, C++20 + JUCE, headless) — commercial-grade DAW engine powering Waveform, zero UI.
- **openDAW** (AGPL-3.0-or-later, TypeScript + Rust/WASM) — cleanest modern web-native collaborative DAW, same licence as 3DAW.
- **Zrythm 2** (AGPL-3.0-or-later + §7 trademark, C++23 + Qt6/QML + JUCE) — modern desktop rewrite with harmony tools & multi-OS packaging.
- **Audacity 4.0** (GPL-3.0 / code GPL-2.0-or-later, C++ + Qt6) — SOTA open-source destructive/non-destructive audio editor & repair suite.
- **LMMS 1.3** (GPL-2.0-or-later, C++ + Qt) — pattern-based producer DAW with 20+ native instruments & 47 plugins.
- **SoundCraft** (MIT OR Apache-2.0, Rust + egui/wgpu, pre-alpha) — clean-room Pro Tools reimplementation with MCP/CLI/parity metrics.
- **BespokeSynth** (GPL-3.0, C++) — live-patchable modular DAW/synth (190+ modules, Python live-coding).
- **Carla** (GPL-2.0-or-later, C++/Python) — SOTA open-source plugin meta-host, rack/patchbay, cross-arch/process bridging, OSC.
- **Qtractor** (GPL-2.0-or-later, C++ + Qt) — lean Linux audio/MIDI DAW with CLAP/VST3/LV2 + Rubber Band.
- **Helio** (GPL-3.0, C++ + JUCE) — composition-first sequencer (microtonal temperaments, palette chord constructor, clip modifiers, VCS).
- **ossia score** (GPL-3.0, C++ + Qt) — SOTA intermedia timeline (audio + video + shaders + OSC/MIDI/DMX/Serial).
- **MusE / Rosegarden** (GPL-2.0-or-later, C++ + Qt) — mature MIDI event-list & music notation sequencers.

### Subsystem-by-Subsystem Spec Matrix

Legend: **Full** = production-grade · **Part** = partial / basic · **Plan** = in progress/pre-alpha · **—** = absent.

| Spec Domain / Feature | 3DAW (now) | Ardour 9.5 | Tracktion Eng | openDAW | Zrythm 2 | Audacity 4 | LMMS 1.3 | SoundCraft | Specialized Leader |
|---|---|---|---|---|---|---|---|---|---|
| **Cross-platform desktop (macOS/Win/Linux)** | macOS (Linux part, Win stub) | **Full** | **Full** (+iOS/And) | Web only | **Full** (CMake/CPack) | **Full** | **Full** | Plan | Carla / Qtractor (Linux) |
| **Web / WASM build** | **Full** (WebGPU+Worklet) | — | — | **Full** (native) | — | — | — | Part | openDAW |
| **Playback disk streaming** | — (RAM) | **Full** | **Full** (mmap+stream) | Part (OPFS) | Part | **Full** (SQLite blocks) | — (RAM) | Part | Ardour / Tracktion |
| **Parallel multi-core audio graph** | **Full** (macOS only) | **Full** | **Full** | — (single Worklet) | **Full** (fork-join) | Part | Part | Part | Ardour / Tracktion / Zrythm |
| **Graph-wide PDC (incl. sends/sidechain)** | **Full** | **Full** | **Full** | **Full** | **Full** | — | Part | **Full** | Ardour / Tracktion / 3DAW |
| **Multi-channel / Surround / Immersive** | — (Stereo) | **Full** (arbitrary N-ch) | **Full** | — (Stereo) | — (Stereo) | Part (multi-ch) | — (Stereo) | **Full** (9.1.6+Ambisonics) | Ardour / SoundCraft |
| **Stereo / Multi-track hardware recording** | Part (1-ch/track) | **Full** | **Full** | Part (WebAudio) | **Full** | **Full** | — | Part | Ardour / Tracktion |
| **VCA faders** | — | **Full** (nested) | Part (submix) | — | — | — | — | **Full** | Ardour / SoundCraft |
| **Selectable pan laws** | — (fixed +3dB) | **Full** (VBAP/stereo) | **Full** | — | Part | — | — | **Full** | Ardour |
| **Tempo & Time-Signature Maps** | — (static) | **Full** (ramps/curves) | **Full** (curves+keys) | **Full** | **Full** | — (dropped A4) | Part | **Full** | Ardour / Tracktion |
| **Clip Warping / Elastic Audio** | **Full** (7 modes, R26 PGHI) | **Full** (RB/StaffPad/ST) | **Full** (Elastique/RB/ST) | **Full** (Signalsmith) | Part (RB) | **Full** (StaffPad) | Part | Part (offline WSOLA) | **3DAW** (PGHI) / Ardour |
| **Session / Clip Launcher (Live-style)** | **Full** (256 scenes) | **Full** (Cue slots) | Part (Clip launcher) | — | Part | — | — | — | **3DAW** / Ardour / Giada |
| **Takes / Comping / Playlists** | **Full** (64 lanes) | **Full** (Playlists) | **Full** (Comping) | — | — | — | — | **Full** | Ardour / Tracktion / 3DAW |
| **Clip / Region FX (arbitrary chain)** | Part (Shaper lanes) | **Full** (Region FX) | **Full** (Clip FX) | — | — | Part | — | **Full** (AudioSuite) | Ardour / Tracktion |
| **Arrangement Sections (reorderable)** | — (Locators only) | **Full** | Part | — | — | Part | — | Part | Ardour |
| **Groove Extraction / Templates** | Part (project field) | — | **Full** | **Full** (MIDI+audio) | — | — | — | — | openDAW / Tracktion |
| **Modular Audio Rack / Node Graph** | — (serial chain) | Part (pin matrix) | **Full** (Racks) | Part (modular) | Part (routing) | — | — | Part | BespokeSynth / Carla / Tracktion |
| **Automation Modes (R/T/L/W/Trim)** | Part (R/T/L) | **Full** (R/T/L/W/Play) | **Full** | Part | Part | Part | Part | **Full** (R/T/L/W/Trim) | Ardour / SoundCraft |
| **Automation Items (pooled clips)** | — | — | Part | **Full** | **Full** | — | **Full** | — | openDAW / Zrythm |
| **Bitwig-style Modulators (LFO/Env/etc.)** | **Full** | — | **Full** (Modifiers) | Part | **Full** | — | Part | — | **3DAW** / Tracktion / Bespoke |
| **MIDI 1.0 Input & Output** | Part (Input only) | **Full** | **Full** | Part (WebMIDI) | **Full** | — (dropped A4) | **Full** | Part | Ardour / Tracktion / Qtractor |
| **MPE / Per-Note Expression** | **Full** | Part | **Full** | — | Part | — | — | — | **3DAW** / Tracktion |
| **MIDI 2.0 (UMP / MIDI-CI)** | — | Part (OS-dependent) | Part | — | — | — | — | — | `libremidi` (BSD) |
| **MIDI Clock / MTC / MMC / SMPTE LTC** | — (Link only) | **Full** (LTC+MTC+Clock) | **Full** (MTC/Clock) | — | Part | — | — | Part | Ardour (`libltc`) |
| **Hardware Control Surfaces (MCU/OSC/Push)** | — | **Full** (MCU/OSC/Push2/LP) | **Full** (MCU/HUI/custom) | — | Part | — | Part | — | Ardour / Carla |
| **Show Control / Lighting (DMX/Art-Net)** | — | — | — | — | — | — | — | — | **ossia score** (`libartnet`/`OLA`) |
| **Harmony / Scale / Microtonal Tools** | Part (scale+chord stamp) | Part (9.5 chord edit) | Part (chord track) | Part (scale matrix) | **Full** (chord suggest) | — | Part (microtonal) | — | **Helio** / Zrythm |
| **Plug-in Formats Hosted** | CLAP, VST3, AU | VST2/3, AU, LV2, LADSPA, CLAP | VST2/3, AU, AAX | **WCLAP** (browser) | CLAP, VST3, AU, LV2, LADSPA | VST3, AU, LV2 | VST2/3 (bridge), LV2 | CLAP, VST3, AU | Carla / Ardour / Zrythm |
| **Plug-in Crash Sandboxing / Bridging** | **Full** (shm sandbox) | — (in-process) | — (in-process) | **Full** (WASM) | Part (Carla) | — | Part (remote VST) | — | **3DAW** / Carla |
| **Built-in Instruments Depth** | 4 (Sampler/Drums/Specimen/FM) | Basic (ACE/GMSynth) | Basic (4OSC/Sampler) | ~6 (FM/Phys/Drum) | Basic | — | **20+** (Zyn/chip/etc.) | Basic | LMMS / Surge XT / Vital / sfizz |
| **Built-in Mixing FX & Metering Depth** | **Full** (Pro-Q/R2/Shaper/LUFS) | Good (ACE/x42) | Good (stock rack) | Good (Convolver/FX) | Basic | Good | Good (LOMM/47 FX) | Good | **3DAW** / LSP / Airwindows |
| **Audio Repair & Spectral Editing** | — (view only) | — | — | — | — | **Full** (DeNoise/Click/SpecSel) | — | — | **Audacity 4** |
| **Mastering Helpers (Ref / Loudness / Auto-EQ)** | Part (LUFS target on export) | **Full** (Loudness Asst) | — | **Full** (Matchering+AutoEQ) | Part (K-meter) | Part (LUFS norm) | — | — | **openDAW** / Ardour |
| **ML Analysis on Import (Tempo/Stems/A2M)** | Part (SwiftF0 in Tune) | — | — | **Full** (Demucs/BP/Tempo) | Part (loop tempo) | Part (MIR tempo) | — | — | **openDAW** / Audacity MIR |
| **Interchange (`.als` / DAWproject / AAF / `.flp` / `.ptx`)** | `.als` R/W, AAF R/W | AAF, `.ptx` (`ptformat`) | Edit XML, OMF/AAF | **DAWproject** R/W | — | `.aup4` | `.flp` (partial) | AAF R (hostile-safe) | **3DAW** + openDAW + Ardour |
| **Video Track / Sync / Export** | — (`D47` Blender planned) | **Full** (xjadeo/FFmpeg/LTC) | **Full** (video track) | — | — | — | — | **Full** | Ardour / ossia score |
| **Live Multiplayer Co-Editing** | **Full** (Loro + iroh P2P) | — | — | **Full** (Yjs P2P) | — | — | — | — | **3DAW** / openDAW |
| **Branching History / Undo DAG** | **Full** (R27 BLAKE3 + merge) | — (linear XML) | — (linear) | — (linear) | — (linear) | — (linear) | — (linear) | — (COW linear) | **3DAW** / Helio VCS |
| **AI / MCP / Headless CLI Automation** | **Full** (built-in MCP) | Part (community MCP) | — | — | — | — (dropped A4) | — | **Full** (CLI+MCP+inspect) | **3DAW** / SoundCraft |
| **User Scripting inside DAW** | — (MCP external) | **Full** (181 Lua scripts) | — | Part (Werkstatt JS) | Part (Guile) | — (Nyquist) | — | — | Ardour / Bespoke (Python) |

---

## 4. SOTA Open-Source Synth, FX, DSP & Infrastructure Library Catalog

Every item below has been verified for compatibility with 3DAW's **AGPL-3.0-or-later** licence (`D4`, `D42`, `D183`). Under GPL-3 / AGPL-3 §13, **MIT, BSD, ISC, Apache-2.0, zlib, LGPL-2.1/3, GPL-2.0-or-later, GPL-3.0, and AGPL-3.0** are all combinable with attribution; **GPL-2.0-only** and proprietary freeware are excluded.

### 4.1 Core Infrastructure & Protocol Libraries (High Leverage, Zero DOM Conflict)

| Library | What It Gives 3DAW | Lang | Licence | AGPL-3 Fit | Integration Route |
|---|---|---|---|---|---|
| **`libremidi`** | Cross-platform **MIDI 1.0 + MIDI 2.0 (UMP)** input & **output** (macOS/Win/Linux/WebMIDI) | C++20 | **BSD-2-Clause** | ✔ Permissive | Small C ABI shim (`src/engine/midi_shim.cpp`) — solves MIDI Out + Win/Linux MIDI + MIDI 2.0 in one shot |
| **`miniaudio`** | Single-header cross-platform audio I/O (WASAPI, CoreAudio, ALSA, PipeWire, JACK) | C (single `.h`) | **MIT-0 / Public Domain** | ✔ Permissive | Drop-in backend for **Windows WASAPI** & Linux device enumeration while keeping Zig CoreAudio on macOS |
| **`liblo`** | Complete Open Sound Control (OSC) server/client over UDP/TCP | C | **LGPL-2.1+** | ✔ Compatible | Direct Zig `@cImport` — powers OSC control surfaces (TouchOSC, Open Stage Control, Ardour-style banking) |
| **`libartnet`** / **`libola`** | DMX512 / Art-Net network lighting control (`D48` lasers/lights) | C / C++ | **LGPL-2.1+** (`libola` client) | ✔ Compatible | Direct C call from Zig (Art-Net UDP is also tiny enough to write natively in Zig; `libartnet` gives spec reference) |
| **`libltc`** | SMPTE / Linear Timecode (LTC) encode & decode (used by Ardour) | C | **LGPL-3.0-or-later** | ✔ Compatible | Direct Zig `@cImport` — unlocks hardware/video timecode sync |
| **`libptformat`** (Ardour) | Reads legacy Pro Tools `.ptf` / `.ptx` sessions | C++ | **GPL-2.0-or-later** | ✔ Compatible | Isolated C ABI shim for `src/io/` (`D66` Pro Tools interchange) |
| **Bitwig `DAWproject` spec + `openDAW/lib-dawproject`** | Open cross-DAW XML+ZIP exchange (Bitwig, Studio One, Cubase 14+, openDAW) | XSD / TS | **MIT** (spec) / **AGPL-3** (openDAW) | ✔ Same licence | Native Zig `src/io/dawproject.zig` (`D181`), referencing openDAW's tested edge cases |
| **Cockos `WDL`** (`justinfrankel/WDL`) | High-grade resampling, FFT, and **EEL2 / JSFX** JIT-compiled user DSP scripting runtime | C / C++ | **zlib-style permissive** | ✔ Permissive | Optional future user-scriptable DSP/MIDI effects (REAPER's JSFX model) if ever wanted alongside MCP |
| **Audacity `au3-music-information-retrieval`** (`loop-tempo-estimator`) | wx-free loop BPM & meter estimation on import (also used by Zrythm) | C++ | **GPL-2.0-or-later** | ✔ Compatible (`D39`) | C ABI shim or Zig port for auto-tempo on audio import |
| **Audacity wx-free `NoiseReduction`, `ClickRemoval`, `TimeFreqSelection`** | Profile-based spectral noise reduction, click repair, time×freq selection | C++ | **GPL-2.0-or-later** | ✔ Compatible (`D39`) | Offline C ABI shim first (`D39`), Zig rewrite later |
| **SoundCraft** (`storytold/soundcraft`) | Hostile-input AAF bounds, Session Audio Health diagnostics, RT-safe logger, menu parity harness | Rust | **MIT OR Apache-2.0** | ✔ Permissive | Port design/algorithms cleanly to Zig (`src/io/aaf.zig`, `src/mcp/`) |
| **Firewheel** (`BillyDM/Firewheel`) | Modern Rust real-time audio graph architecture (successor to Meadowlark) | Rust | **MIT OR Apache-2.0** | ✔ Permissive | Reference for multi-channel / modular graph scheduling (3DAW's `src/engine/graph.zig` is already further along in DAW features) |

### 4.2 SOTA Open-Source Instruments, Synths & Samplers

| Project | Capability | Lang | Licence | AGPL-3 Fit | Best Reuse Path |
|---|---|---|---|---|---|
| **`sfizz`** | Industry-standard **SFZ multisample player** (disk streaming, round-robin, keyswitches, filters, CC mod — plays free orchestral/piano/drum libraries) | C++ (C API!) | **BSD-2-Clause** | ✔ Permissive | **Embed directly via its official C API (`sfizz.h`)** as a native 3DAW instrument — instant pro acoustic/sampled instrument ecosystem! |
| **`FluidSynth`** | SoundFont 2/3 (`.sf2`/`.sf3`) wavetable/sample synth | C | **LGPL-2.1+** | ✔ Compatible | Optional C API fallback if SF2/GM MIDI playback is needed (`sfizz` is higher quality for SFZ) |
| **Surge XT** + **`sst-filters` / `sst-effects` / `sst-waveshapers`** | Flagship hybrid synth (wavetable, FM, physical, 3 osc × 2 scenes, 30+ filter types, huge FX rack) | C++ | **GPL-3.0-or-later** | ✔ Compatible (`D183`) | **Two options:** (1) Bundle/install Surge XT as a **CLAP plugin** (zero maintenance), AND/OR (2) link modular `sst-filters`/`sst-waveshapers` behind C ABI for native 3DAW synths & `Saturn`-class saturation |
| **Vital** (`mtytel/vital`) | Spectral/wavetable synth (closest OSS peer to Serum) | C++ | **GPL-3.0** *(never use "Vital" trademark)* | ✔ Compatible | Better as optional external CLAP/VST3 than embedded C++ (large monolithic codebase; open-source repo lags commercial build; trademark restricted) |
| **Odin 2** | 24-voice hybrid poly-synth (analog, wavetable, chip, FM, vector, mod matrix) | C++ | **GPL-3.0** | ✔ Compatible | Ship/recommend as **CLAP** plugin, or study/port oscillator DSP |
| **Dexed** | Cycle-accurate 6-operator DX7 FM synth (reads thousands of `.syx` patches) | C++ | **GPL-3.0** | ✔ Compatible | Ship as **CLAP** or lift its tiny `msfa` C++ core into 3DAW's `fm` device to gain 6-op DX7 compatibility |
| **Cardinal** | Full Eurorack modular synth environment (hundreds of VCV-ecosystem modules in one binary) | C++ | **GPL-3.0** | ✔ Compatible | Ship/recommend as **CLAP** plugin (gives instant Eurorack modular power without maintaining 800+ modules in core) |
| **LMMS `SlicerT` & `LOMM`** | Transient-slice-to-MIDI instrument; OTT-style 3-band upward/downward multiband | C++ | **GPL-2.0-or-later** | ✔ Compatible | Clean, small DSP algorithms — port directly to Zig (`src/dsp/`) |

### 4.3 SOTA Open-Source Effects, Mastering & Analysis DSP

| Project | Capability | Lang | Licence | AGPL-3 Fit | Best Reuse Path |
|---|---|---|---|---|---|
| **`openDAW` `crates/matchering` & `AutoEq.ts` & `Groove Imprint`** | Reference-track mastering (level+EQ+limiter), 1/6-oct pink-tilt Auto-EQ, MIDI+audio groove extraction | Rust / TS | **GPL-3.0** / **AGPL-3.0** | ✔ Exact match | **Direct Zig port** (`D183`) — small, clean, tested modules; works natively on desktop + WASM |
| **`zita-convolver`** | Partitioned low-latency FFT convolution engine (used by Ardour) | C++ | **GPL-3.0-or-later** | ✔ Compatible | C ABI shim or Zig port — gives 3DAW a true **Convolution (IR) Reverb** & cabinet loader |
| **`Airwindows`** (`airwin2rack` / Consolidated) | 300+ ultra-compact analog/console/tape/clipper/dither/character DSP algorithms | C++ | **MIT** | ✔ Permissive | **Cherry-pick & port to Zig** (each effect is ~100–300 LOC, zero deps) — instantly enriches `saturator`, `limiter` vintage mode (R29), console bus warmth, and sound-goodizer (`D19`) |
| **`ChowDSP`** (`ChowTapeModel`, `BYOD`, `chowdsp_wdf`) | Physical-modeling tape emulation & Wave Digital Filter distortion/filters | C++ | **GPL-3.0** (some utils BSD) | ✔ Compatible | Bundle `ChowTapeModel` as CLAP or wrap/port specific WDF stages for `Saturn 2` stand-in (R29) |
| **`LSP Plugins`** (Linux Studio Plugins) | Studio-grade EQ, 8-band Multiband Dynamics, Limiter, Spectral Analyzer, Gate, Sidechain | C++ | **LGPL-3.0-or-later** | ✔ Compatible | Bundle as CLAP plugins or study DSP reference (3DAW's native EQ/Reverb/Limiter already cover much of this) |
| **`ZL Equalizer 2`** | Pro-Q-class dynamic EQ | C++ (JUCE) | **AGPL-3.0** | ✔ Same licence | Listening/algorithm reference only (3DAW's native `dsp/eq.zig` already covers 24 bands + dynamic + 3 phase modes) |
| **`Spectral Compressor`** (`nih-plug`) | Dynamic spectral resonance suppression (soothe2 / Ozone Clarity stand-in, R29) | Rust | **GPL-3.0** (plug-in) / **ISC** (framework) | ✔ Compatible | Port algorithm to Zig to back both `D176` (EQ resonance colouring) and R29's new **Resonance** device |
| **`master_me`** | Automatic broadcast/streaming mastering chain (leveler + brickwall limiter) | C++ | **GPL-3.0** | ✔ Compatible | Reference / port leveler ideas alongside `Matchering` + Ardour's Loudness Assistant presets |
| **`Dragonfly Reverb`** | Hall / Room / Plate / Early Reflections (Freeverb3-based) | C++ | **GPL-3.0-or-later** | ✔ Compatible | Optional CLAP or reference (3DAW's 16-line FDN `dsp/reverb.zig` already excels) |
| **`Signalsmith Stretch`** / **`Rubber Band`** | Polyphonic time-stretch & pitch-shift | C++ | **MIT** / **GPL-2+** | ✔ Compatible | Reference/benchmark only — 3DAW's `R26` PGHI warp + `Beats` + PSOLA already beats Signalsmith on harmonic/microtonal accuracy |
| **`libebur128`** | Reference EBU R128 / BS.1770 loudness & true-peak library | C | **MIT** | ✔ Permissive | Not needed — 3DAW's `src/dsp/loudness.zig` already implements BS.1770-4 LUFS/LRA/4× True Peak natively |

---

## 5. Equal Evaluation of the Three Architectural Reuse Paths

The core strategic question: **Should 3DAW keep its core and pull in modules (Path A), wrap a mature headless C++ DAW engine underneath its UI (Path B), or fork a complete mature OSS DAW app and enhance it (Path C)?**

### 5.1 Side-by-Side Architecture Comparison

| Criterion | Path A: Keep 3DAW Core + Adopt Modules & CLAP Packs | Path B: Wrap Headless Engine (`Tracktion Engine` or `libardour`) | Path C: Fork Complete OSS DAW (`Ardour 9.5`, `Zrythm 2`, `openDAW`) |
|---|---|---|---|
| **Reuse of 3DAW's existing ~210k LOC** | **100% kept** | ~55% kept (UI + MCP kept; `core/`, `engine/`, `dsp/`, `plugins/`, `io/`, `web/` replaced or double-wrapped) | **~5–15% kept** (nearly total rewrite onto host app's stack) |
| **Time to "complete pro DAW" feature parity** | **Fastest net time** (libraries close MIDI Out, Windows audio, OSC/DMX, LTC, SFZ, convolution, repair, DAWproject, Matchering, synth/FX packs in weeks; 5 Zig engine milestones remain) | **Deceptively slow**: gains disk streaming, tempo maps, multi-ch, and Win/Linux I/O fast, then spends **6–12+ months** fighting C ABI glue and CRDT/undo state sync | **Instant** for the forked app's *existing* feature set, **longest** to get back 3DAW's actual product vision (Live+Blender WebGPU UI, multiplayer, MCP, Alchemy) |
| **Live Multiplayer (`D14`/`D38` Loro + iroh)** | **Native & intact** | **Severe collision:** Tracktion (`juce::ValueTree`) & `libardour` (`XMLNode`/`Session`) assume single-writer mutable C++ trees; bi-directional sync with Loro CRDT + per-user undo is fragile and bug-prone | **Lost** on Ardour/Zrythm/LMMS (would have to retrofit CRDT onto C++ DOM); only `openDAW` has collab (browser-only Yjs) |
| **Branching History DAG (`D127`–`D138`)** | **Native & intact** | **Broken / degraded** (host engines own linear `UndoManager` / XML state diffs) | **Lost** (every mature desktop OSS DAW has linear undo) |
| **WebGPU 120 fps UI, Blender Areas & Looks (`D9`/`D27`/`D122`/Alchemy/3MAGIC)** | **Native & intact** | **Intact** (Tracktion has no UI; `libardour` is headless) | **Lost** (Ardour = GTK2/Cairo; Zrythm = Qt6/QML; openDAW = browser DOM) |
| **Built-in MCP & Automated UI Testing (`D13`)** | **Native & intact** (comptime reflection over `core.Command`) | **Degraded** (commands must cross C ABI into C++ engine; loses single-source-of-truth command model) | **Lost** (must bolt MCP onto GTK/Qt/browser app) |
| **WASM Web Build (`R24`)** | **Native & intact** (Zig DSP + AudioWorklet) | **Lost** (neither Tracktion Engine nor `libardour` builds cleanly to WASM AudioWorklet) | **Lost** (except `openDAW`, which *only* runs in browser and loses desktop native hosting!) |
| **R26 PGHI Warp & 17 Native CLAP/VST3/AU Devices** | **Native & intact** | Must wrap every Zig device as C++ `Plugin` subclasses (double FFI) or discard them | **Lost** or reduced to external plugins |
| **Plug-in Crash Isolation (`D46`) & Native CLAP (`D41`)** | **Already built** (`src/plugins/sandbox.zig`, `clap.zig`) | **Regression:** neither Tracktion nor `libardour` has 3DAW's shm crash-isolating plugin sandbox | **Regression** (Ardour/Tracktion run plugins in-process; only Carla/LMMS bridge) |
| **Build Simplicity & Toolchain (macOS 27 / Zig 0.16)** | **Clean** (`zig build` + targeted C/C++ shims) | **Heavy:** Tracktion pulls full C++20 + JUCE + CMake; `libardour` pulls WAF, glibmm, sigc++, boost, etc. | **Heavy** (Ardour/Zrythm/Audacity 4 require huge native C++/Qt/GTK toolchains) |
| **Decisions Contradicted** | **Zero** (directly fulfills `D39` & `D183`) | Contradicts `D7`, `D37`, `D38`, `D41`, `D46`, `D127`, `R24` | Contradicts `D7`, `D9`, `D13`, `D14`, `D27`, `D37`, `D38`, `D40`, `D122`, `D127` |

### 5.2 Deep-Dive: Why Wrapping Tracktion Engine or `libardour` (Path B) Is a Trap *Specifically for 3DAW*

If 3DAW were starting from line 0 today and did **not** need CRDT multiplayer, branching DAG undo, WASM web builds, or a Zig engine, **Tracktion Engine** would be an outstanding foundation — it powers a real commercial DAW (Waveform), has zero UI opinions, and runs on 6 OSes.

However, for **3DAW as it exists today (210k LOC)**:
1. **3DAW already finished the hardest 80% of the engine** — lock-free CoreAudio HAL, aggregate devices, parallel workgroups, full per-edge PDC, 7 warp modes (including multi-band PGHI), MPE, Session + Arrangement engines, 18 DSP/instrument devices, out-of-process sandboxed VST3/AU/CLAP hosting, and `.als` + AAF I/O.
2. **The remaining 20% of engine gaps are much smaller than the glue/reconciliation cost of Path B.** Building playback disk streaming, a tempo/meter map, stereo recording, and Windows WASAPI (using `miniaudio`) directly in 3DAW's Zig engine is ~4–8 weeks of clean, well-scoped work. By contrast, bridging Loro CRDT + R27 op-DAG + MCP commands + WebGPU real-time meters/playheads across a C ABI into `juce::ValueTree` (Tracktion) or `libardour::Session` creates permanent two-world impedance bugs (state drift, lock contention on the message thread, double latency, broken per-user undo).
3. **`libardour` specifically** is tightly coupled to `libpbd`, `libtemporal`, `libevoral`, and GLib/sigc++, making it far more painful to embed as a library inside a Zig binary than its clean conceptual name suggests.

### 5.3 Deep-Dive: Why Forking a Complete App (Path C) Fails the "Enhance" Test

- **Forking Ardour 9.5** gives you a world-class traditional DAW on day 1, but its UI (`gtk2_ardour`) is a decades-old GTK2/Cairo stack — you cannot cleanly build 3DAW's 120 fps WebGPU UI, Blender-area layout, Live-faithful workflow, Liquid Glass / Aero / 3die / Alchemy Sanctuary / 3MAGIC workspaces, or live CRDT multiplayer inside it.
- **Forking Zrythm 2** trades a working 210k LOC Zig/WebGPU app for an *in-progress* C++23/Qt6 rewrite that still lacks multiplayer, op-DAG, `.als` round-trip, and MCP.
- **Forking openDAW** locks 3DAW inside a browser sandbox — you immediately lose native macOS/Windows desktop VST3/AU/CLAP plugins (Serum 2, Pro-Q, ShaperBox, etc.), CoreAudio/ASIO low-latency recording, and Ableton Link. **Instead, because openDAW is AGPL-3.0-or-later (exact same licence as 3DAW!), Path A lets us port its best modules directly into 3DAW with full legal clarity.**
- **Forking Audacity 4 / LMMS / Qtractor** fails on core architecture (audio editor without MIDI/mixer, legacy pattern-only UI, or Linux/JACK-only design).

---

## 6. Recommended Blueprint: The 4-Layer "Complete App" Plan (Path A)

Keep 3DAW's Zig + WebGPU + Loro + R27 DAG + MCP core completely intact, and assemble the "complete DAW" across **four clean layers** (zero architectural compromises, 100% licence-clean under `D4`/`D42`/`D183`):

### Layer 1 — Drop-In C / C++ Infrastructure Shims (Close Platform & Protocol Gaps Fast)
*Follows the exact proven pattern of `src/link/` (`libabl_link.a`) and `src/plugins/shim/` (`libtdaw_pluginhost.dylib`).*
1. **`libremidi` (BSD-2)** → Cross-platform **MIDI 1.0 + MIDI 2.0** input AND **external MIDI output** (macOS, Windows, Linux). Unlocks hardware synths & MIDI show control.
2. **`miniaudio` (MIT-0)** → Instant **Windows WASAPI** audio I/O + multi-device Linux enumeration (keeps 3DAW's custom Zig CoreAudio HAL on macOS).
3. **`sfizz` (BSD-2)** → Native **SFZ multisample instrument** via `sfizz.h` C API (gives 3DAW immediate pro acoustic instruments: pianos, strings, drums, orchestral kits).
4. **`zita-convolver` (GPL-3+)** → Zero-latency partitioned **Convolution (IR) Reverb** device.
5. **`liblo` (LGPL-2.1+) + `libartnet` (LGPL-2.1+)** → **OSC** control surfaces (TouchOSC / Open Stage Control) + **DMX/Art-Net** lighting/laser control (`D48`).
6. **`libltc` (LGPL-3+)** → **SMPTE / LTC** timecode sync (pairs with `D47` video/Blender).
7. **Audacity wx-free DSP (`D39`, GPL-2+)** → `au3-music-information-retrieval` (`loop-tempo-estimator`) for auto-tempo on import, plus offline `NoiseReduction` & `ClickRemoval` for spectral repair.
8. **`libptformat` (GPL-2+, from Ardour)** → Pro Tools `.ptx`/`.ptf` session reader (complements 3DAW's AAF reader).

### Layer 2 — Direct Zig Ports of High-Value OSS Modules (Native Desktop + WASM)
1. **From `openDAW` (AGPL-3 / GPL-3)**: `DAWproject` read/write (`D181`), `Matchering` reference mastering, `Auto-EQ`, `Groove Imprint` (MIDI + audio transient extraction).
2. **From `Airwindows` (MIT)**: Curated tape/console/clipper/analog saturation primitives (100–300 LOC each) to level up `saturator`, `limiter` vintage mode (R29), and sound-goodizer (`D19`).
3. **From `Spectral Compressor` (`nih-plug`, GPL-3)**: Spectral resonance suppression for `D176` + R29's Resonance device.
4. **From `LMMS` (GPL-2+)**: `LOMM` (OTT-style upward/downward multiband) & `SlicerT` (slice-to-MIDI).
5. **From `SoundCraft` (MIT/Apache-2.0)**: Hostile-input AAF bounds audit on `src/io/aaf.zig`, Session Audio Health diagnostics, RT-safe logger, automated Live/FL/PT menu-parity scorer, headless `--cmd … --bounce` CLI.
6. **From `Helio` (GPL-3) / `Zrythm` (AGPL-3)**: Palette chord constructor, rescale preview, chord track + next-chord suggestions.
7. **From `Ardour` (GPL-2+)**: Loudness Assistant streaming-target preset UI (3DAW's `export.encode` already has BS.1770 LUFS targeting — just needs the UI presets in Render & Main!), named Arrangement Sections sidebar.

### Layer 3 — Curated Open-Source "Extended Studio Pack" via 3DAW's Native CLAP Host
Because 3DAW already has a **native CLAP host + crash-isolating sandbox**, we don't need to rewrite massive synths or modular racks in Zig to ship a "complete" studio:
- **Synths**: **Surge XT** (GPL-3), **Odin 2** (GPL-3), **Dexed** (GPL-3) — optional bundled or one-click downloadable CLAP pack *(remember rule: get owner's OK before downloading any binaries)*.
- **Modular**: **Cardinal** (GPL-3, Eurorack modular CLAP).
- **FX / Mastering**: **LSP Plugins** (LGPL-3), **ChowTapeModel** (GPL-3), **Dragonfly Reverb** (GPL-3), **Airwindows Consolidated** (MIT).
- *(Optional deeper step later)*: Link `sst-filters` / `sst-effects` / `sst-waveshapers` (GPL-3+) directly into native Zig instruments/FX if we want native UI/MPE/CRDT integration on them.

### Layer 4 — The 5 Core Engine Milestones That Must Live in 3DAW's Zig Core
No external library can replace these cleanly without breaking CRDT/DAG/WebGPU; finishing them makes 3DAW's native core truly pro-complete:
1. **Playback disk streaming** (`io/media.zig` + `engine/`): stream long audio clips from disk via lock-free ring buffers (keep short clips in RAM) so 200-track multitrack/podcast/film sessions don't exhaust memory.
2. **Tempo & time-signature maps** (`core/time.zig` + `engine/` + `io/als.zig`): piecewise-linear tempo automation & bar meter changes (unlocks real film/live-band/progressive projects + complete `.als`/AAF/DAWproject fidelity).
3. **Stereo recording & multi-channel bus architecture** (`engine/record.zig`, `engine/graph.zig`): stereo 2-ch track recording first, then N-channel bus generalization (5.1/7.1/immersive later).
4. **Rack Node Graph (`D12`), Clip FX (`D184`), VCAs, Write/Trim Automation & Automation Items**: closes the remaining pro mixing/routing gaps against Ardour, Tracktion, and Pro Tools.
5. **Windows & Linux full desktop parity**: Win32 window + `wgpu-native` + `miniaudio` WASAPI + `libremidi` + Windows JUCE/CLAP host + cross-platform `libcollab` builds.

---

## 7. Open Decisions for the Owner (Before Any Building Starts)

No code or dependencies have been added. If you want to move forward from R33, here are the concrete architectural calls to settle (each becomes a numbered `D`-line in `docs/DECISIONS.md`):

1. **Architecture Path**: Confirm **Path A** (keep 3DAW's Zig + WebGPU + Loro + R27 DAG + MCP core, and adopt OSS libraries/ports/CLAP packs via the 4-layer plan), or tell me if you want a deeper spike/prototype on Path B (`Tracktion Engine`) despite the CRDT/DAG/WASM trade-offs.
2. **C / C++ Library Shims vs. Pure Zig**: Under `D183`/`D39`, are you happy adding small, well-isolated C/C++ shims for high-leverage infrastructure (**`libremidi`**, **`miniaudio`** for Windows, **`sfizz`** for SFZ sampler, **`zita-convolver`**, **`libltc`**, **`liblo`**), or do you prefer pure Zig rewrites for some of those?
3. **Bundled Open-Source CLAP Pack**: Should 3DAW eventually ship (or offer an opt-in pack of) GPL-3/LGPL-3 CLAP instruments/FX (**Surge XT**, **Odin 2**, **Dexed**, **Cardinal**, **ChowTape**, **LSP**), or keep the default install lean and native-only?
4. **Core Engine Priority Order**: Among the 5 Zig core milestones — **(a) playback disk streaming**, **(b) tempo & meter maps**, **(c) stereo/multi-channel recording & buses**, **(d) Rack Node Graph (`D12`) + Clip FX (`D184`) + VCAs**, **(e) Windows/Linux desktop parity** — which order fits your real music-making workflow (`D100`) best?
5. **Licence Hygiene Note**: Confirm whether we should keep `AGPL-3.0-or-later` clean of `GPL-3.0-only` files where possible (or accept `GPL-3.0-only` binaries, which JUCE 9 already implies per `D42`).

---

## Sources

- **3DAW codebase audit**: direct read-only inspection of `/Users/iori/Desktop/code/3DAW/src/` (352 files, ~210k LOC) and `build.zig` / `build.zig.zon`, plus `docs/DECISIONS.md` (`D1`–`D184`), `docs/SPEC.md`, `docs/research/R2-audacity-audit.md`, `R29-plugin-standins.md`, `R30-open-source-daws.md`.
- **External projects & licences verified (2026-12-17)**:
  - Tracktion Engine (`Tracktion/tracktion_engine`, GPL-3.0 / commercial, C++20 + JUCE)
  - Ardour 9.x / `libardour` / `libptformat` (`Ardour/ardour`, GPL-2.0-or-later)
  - openDAW (`andremichelle/openDAW`, AGPL-3.0-or-later; `crates/matchering`, GPL-3.0)
  - Zrythm 2 (`zrythm/zrythm`, AGPL-3.0-or-later + §7 trademark, C++23 + Qt6/QML + JUCE)
  - Audacity 4 (`audacity/audacity`, GPL-3.0 / code GPL-2.0-or-later, Qt6)
  - LMMS 1.3 (`LMMS/lmms`, GPL-2.0-or-later), Qtractor (`rncbc/qtractor`, GPL-2.0-or-later), Helio (`helio-fm/helio-sequencer`, GPL-3.0), BespokeSynth (`BespokeSynth/BespokeSynth`, GPL-3.0), Carla (`KXStudio/Carla`, GPL-2.0-or-later), ossia score (`ossia/score`, GPL-3.0), SoundCraft (`storytold/soundcraft`, MIT OR Apache-2.0), Bitwig DAWproject (`bitwig/dawproject`, MIT)
  - Synth/FX/DSP & utility libraries: Surge XT + `sst-filters`/`sst-effects`/`sst-waveshapers` (GPL-3.0-or-later), Vital (`mtytel/vital`, GPL-3.0), Odin 2 (GPL-3.0), Dexed (GPL-3.0), Cardinal (GPL-3.0), `sfizz` (BSD-2-Clause), FluidSynth (LGPL-2.1+), Airwindows (MIT), LSP Plugins (LGPL-3.0-or-later), ChowDSP (GPL-3.0), Dragonfly Reverb (GPL-3.0-or-later), ZL Equalizer 2 (AGPL-3.0), `nih-plug` (ISC) / Spectral Compressor (GPL-3.0), `libremidi` (BSD-2-Clause), `miniaudio` (MIT-0), `liblo` (LGPL-2.1+), `libartnet` (LGPL-2.1), OLA (`libola` LGPL-2.1 / daemon GPL-2), `libltc` (LGPL-3.0-or-later), `zita-convolver` (GPL-3.0-or-later), `libebur128` (MIT), Signalsmith Stretch (MIT), Rubber Band (GPL-2+), Cockos WDL / EEL2 (zlib-style permissive), Firewheel (MIT OR Apache-2.0).
