# 3DAW — Specification (skeleton)

Status: **v0.1, 2026-12-05.** Assembled from research threads R1–R11 (proposed SPEC text, §5 of each report). Each section is filled from the research/experiment thread named
in its header (see `RESEARCH.md`). Decisions it must respect are cited as D#. A section is done when
it has: behaviour, data model, UI, MCP surface, tests, and the experiment that proved it.

Section template:

```
### Behaviour      what the user sees and does, step by step
### Data model     what is stored in the project (CRDT-safe, D14)
### Engine         realtime-thread work, latency, allocation rules
### UI             layout, states, motion tokens used (design/tokens.json)
### MCP            tools/resources exposed (D13)
### Tests          automated MCP tests + golden-audio tests
### Experiment     link to experiments/<R#>/ and its result
### Open           questions left
```


---

## 1. Product overview
Open-source DAW (D1, AGPL — D4/D42) with Live's topology and workflows and an Ableton-feel look of its own (D10, D44), Blender-style areas (D27), live multiplayer over iroh (D14, D15, D38), a built-in FX suite (D16–D19) and a built-in MCP server that drives everything (D13, D43). Engine and UI in Zig (D7, D9, D40); Rust only for the collaboration core (D37).

## 2. Engine — Zig

**Source:** [R3](research/R3-zig-engine.md) · **Decisions:** D7, D21

> ### Behaviour
> The engine plays and records audio with a constant, reported latency. It never glitches while the user edits (adding or removing tracks and devices, moving clips, turning knobs), whether the edit comes from the UI, MCP or a collaborator. Buffer size is a user setting (default 128 at 48 kHz; 32–2048 allowed). Rendering to a file produces the same samples as playback, faster than realtime.
>
> ### Engine
> - **I/O backends** (own Zig code, no I/O library): macOS = CoreAudio HAL IOProc. When input and output devices differ, the engine creates a private aggregate device (output device is clock master, drift compensation on the others). Windows = WASAPI (shared via `IAudioClient3` low-latency period, plus exclusive mode) and ASIO (Steinberg SDK under GPLv3, compatible with AGPL-3). Linux later (A1).
> - **Threads:** (1) the *audio thread*, owned by the OS driver callback. (2) *Audio workers* for parallel graph processing: realtime threads joined to the device's audio workgroup (`os_workgroup` on macOS, MMCSS "Pro Audio" on Windows). (3) The *control thread*, which owns the project model and is the only writer to the engine. UI, MCP (D13) and CRDT merges (D14) all go through it. (4) *Disk threads* for streaming and recording, connected by SPSC rings.
> - **Realtime rules** (enforced in review and by an `rt` lint): code reachable from `process()` takes no `Allocator`, never locks, never makes a syscall, never logs, and never waits. All buffers are sized when the graph is compiled. Debug builds check this with an allocation tripwire on the audio thread.
> - **Graph updates:** the control thread compiles an immutable `Graph` (topology, node order, buffer assignment, PDC delays) and publishes it with one atomic pointer swap. The audio thread picks it up at the next cycle start and returns the old one through an SPSC retire ring. Only the control thread frees memory. Node state lives in a stable pool keyed by node ID, so swaps never lose delay lines, envelopes or filter memory.
> - **Parameters and automation:** every change is a timestamped event `{sample_time, node, param, value, ramp}` on a wait-free SPSC ring. The audio thread splits the block at each event's exact sample, and parameters ramp per sample. Results do not depend on buffer size. Events that arrive late apply at sample 0 of the current block and are counted.
> - **Plugin delay compensation:** every node reports its latency, and plugins report theirs through the R5 shim. When compiling the graph, the engine computes each path's latency and inserts compensation delays so all paths, sends and sidechains included, meet at the same sample. Total latency is reported to transport (recording is shifted by input + output + graph latency). A latency change recompiles the graph.
> - **Offline render:** the same `process()` driven by a loop with large blocks (4096). It must be bit-identical to realtime for deterministic content (CI test). Plugins are told they are offline.
> - **Budget:** the engine must finish within 0.85 × buffer period (measured: the macOS HAL declares overload at about 87%). The load meter shows engine time against that budget, not against the full period.
> - **xrun accounting:** the backend counts overloads (CoreAudio `kAudioDeviceProcessorOverload`) and device sample-clock discontinuities, and exposes both to the UI and MCP.
> - **Safety:** an output safety limiter (on by default, configurable) catches NaN/Inf and anything above 0 dBFS.
>
> ### MCP (D13)
> `engine.status` (sample rate, buffer, reported latency in/out/graph, xruns, load), `engine.set_buffer`, `engine.render_offline(range, path)`. Parameter writes go through the control thread, never directly to the audio thread.
>
> ### Tests
> Unit: SPSC/slot, sample-accurate events, PDC alignment, block-size independence, offline == realtime. Device test (manual or CI on hardware): 15 s runs at 64/128/256 with 80% synthetic load and 10 ms graph swaps → 0 xruns. Golden audio: offline render hashes.
>
> ### Experiment
> `experiments/R3-zig-engine/`, results in `docs/research/R3-zig-engine.md` §4.

## 3. Audacity libraries & replacement map

**Source:** [R2](research/R2-audacity-audit.md) · **Decisions:** D3, D39, D42

> **Overridden since the report:**
> - Video: no FFmpeg in 3DAW; video export goes through Blender (D47).

> ## 3. Audacity fork & replacement map  ← R2
>
> ### Behaviour
> 3DAW uses Audacity **source code, not the Audacity application** (D3). A pinned, whitelisted subset of Audacity's DSP sources is vendored in `third_party/audacity/` (upstream: `audacity/audacity`, tree `au3/libraries/au3-*`, commit recorded in `third_party/audacity/UPSTREAM`). The subset is built by `build.zig` and reached only through C headers (`au3shim.h`). Nothing from Audacity's UI, track model, undo, project format, audio I/O, plugin hosting, Nyquist, cloud or telemetry code is used. No Audacity name, logo, icon or theme art ships (D6).
>
> ### Kept for the prototype (C ABI shims)
> | Shim | Source | Thread | Replaced in order |
> |---|---|---|---|
> | `au3_compressor_*`, `au3_limiter_*` | dynamic-range-processor | offline/preview only (allocates) | 2 |
> | offline utilities (normalize, loudness, fade, …) | builtin-effects | offline | 3 |
> | `au3_mir_*` tempo/meter | music-information-retrieval | background | 6 |
> | noise reduction, click removal, Paulstretch | builtin-effects | offline | 7 |
> | `au3_timepitch_*` clip warp, pitch, formant | time-and-pitch (StaffPad) | clip/render thread | 8 |
>
> Codecs and resampling call C libraries directly from Zig (libsndfile, FLAC, Ogg/Vorbis, Opus, mpg123, LAME, WavPack, libsoxr; FFmpeg only via runtime `dlopen` of a user-installed copy, never shipped). WAV/AIFF I/O is Zig from M1. FFT and spectrogram are Zig from the start (step 1).
>
> ### Rules
> - Shim ABI: opaque handle; `create(sample_rate, channels, max_block, const params*)`, `process(const float* const* in, float* const* out, int frames) → int`, `destroy`. No C++ types or exceptions cross the boundary. Same conventions as the JUCE shim (§8).
> - Audacity code never runs on the realtime audio thread unless a test proves the wrapper allocation- and lock-free.
> - Every shim has a golden-audio test. The Zig replacement must pass the same test against the shim before the C++ is deleted.
> - Vendoring a new Audacity file requires a license check (§3 table in R2). GPL-3.0-only files are flagged.
>
> ### Data model
> No Audacity data structures enter the project. Two ideas carry over: audio lives in **immutable, content-addressed sample blocks** (shared by all undo/CRDT states and by iroh-blobs sync, §9), and each block stores **pre-computed waveform summaries** (min/max/RMS at 256 and 65536 samples per point) for fast zoomed-out drawing (§4).
>
> ### MCP
> Shims are not exposed directly. Devices and offline operations that use them appear through the normal device/clip-operation tools (§10). `engine.get_info` lists which implementation backs each device (`zig` | `au3`), so tests can assert the migration state.
>
> ### Tests
> `zig build test-au3`: one golden-audio test per shim (fixed input, stored reference WAV, tolerance per device), plus a malloc-counting test that proves which shims are not realtime-safe.
>
> ### Experiment
> `experiments/R2-audacity-audit/shim/`: Audacity compressor and StaffPad time/pitch called from Zig. Compressor ~1800× realtime, StaffPad ~370× realtime, outputs correct (see R2 §4).
>
> ### License
> Audacity sources are GPL-2.0-or-later (SimpleCompressor: GPL-3.0-only). Both combine with 3DAW's AGPL-3.0-or-later under GPL-3 §13 (D4).

## 4. UI framework — Zig window + WebGPU (Dawn)

**Source:** [R4](research/R4-ui-webgpu.md) · **Decisions:** D9, D26, D40

> ### 4. UI framework — Zig window + WebGPU (D9)
>
> **Behaviour.** 3DAW draws its entire UI itself in one native window per OS. The window is owned by Zig code: AppKit via the ObjC runtime on macOS, Win32 + DirectComposition on Windows. Its custom title-bar area holds the control bar; only the OS window buttons are native. It supports per-pixel transparency. The UI renders at the display's refresh rate (60–120 Hz) while anything moves (playhead, meters, animation, drag, scroll). It renders nothing when idle.
>
> **Renderer.** WebGPU through the standard `webgpu.h`, implemented by **Dawn** (pinned dated release, prebuilt). The code must compile against wgpu-native too; CI builds both. Backend-specific code is limited to event polling and native interop, and lives in `ui/gpu/backend_*.zig`. One render pipeline draws instanced 64-byte primitives: SDF rounded rects, glyph quads, line and curve segments. Each primitive carries its own clip rect. A frame is normally one draw call. The surface is configured FIFO with premultiplied alpha, plus CopySrc for screenshots. The app checks occlusion and skips frames when the window is not visible.
>
> **Window structure (macOS).** `contentView` is a plain container. Children are (a) the layer-hosting `NSView` with the `CAMetalLayer` that WebGPU renders into, and (b) native plugin editor views placed as siblings (§8). Frames are paced by the display link (CVDisplayLink today, CADisplayLink once §4-Open-1 is solved) at the screen's `maximumFramesPerSecond`, or a divisor of it in power-saving mode.
>
> **Widget tree.** A retained tree of nodes, each with a stable dotted id derived from model ids (`arrangement.track.{trackId}.clip.{clipId}`, never labels or positions), role, name, bounds, states, value and actions (schema `3daw.ui-tree/1`, §10). Layout runs only when the tree or the window changes. Every frame the UI thread culls the tree against the viewport and emits primitives. Scrolling changes a transform, not the tree. Long lists are virtualised by index (binary search on sorted extents). Hit-testing, accessibility (AX/UIA later) and MCP all read the same tree.
>
> **Text.** HarfBuzz shaping + FreeType (FTL licence) rasterisation into a grayscale glyph atlas keyed by (face, pixel size, backing scale) with LRU eviction. Font discovery and fallback use CoreText/DirectWrite. Bundled fonts: Inter (UI) and JetBrains Mono (values), both OFL. Glyphs snap to physical pixels.
>
> **Threads.** All of the above runs on the main/UI thread. The audio thread is never touched (§2). MCP jobs are drained after OS input and before layout, ≤ 2 ms/frame (§10). Screenshot encoding and other heavy work go to workers.
>
> **Budget (120 Hz, 2880×1800, M3 Pro).** Whole UI ≤ 4 ms CPU and ≤ 4 ms GPU per frame at p99. Arrangement view with 200 tracks / 8.5k clips measured 1.0–1.7 ms CPU p99 and 0.54–0.76 ms GPU (R4).
>
> **MCP surface.** `ui.get_tree` (visible-only / root / depth filters; full tree of a 200-track set is about 1.8 MB, visible-only about 27 KB). `screen.screenshot` reads back the last presented frame by an async GPU copy. Input injection goes through the same queue as OS events.
>
> **Tests.** Frame-time benchmark (`--bench`) in CI on Apple Silicon with fail thresholds: p99 interval ≤ 1.25× budget, ≤ 0.5 % missed. Hit-test self-check (every visible node's centre resolves to that node). Pixel checks against `design/tokens.json` colours. Both backends render identical screenshots (ΔE ≤ 2).
>
> **Experiment.** `experiments/R4-ui-webgpu/`.
>
> **Open.** (1) CADisplayLink callbacks. (2) Windows transparency via a DComp swap chain (Dawn SharedTextureMemory / composition surface). (3) Text-stack integration in Zig build.

## 5. Layout & views

**Source:** [R1](research/R1-ableton-study.md) · **Decisions:** D10, D27, D30, D31, D44

> **Overridden since the report:**
> - Motion: every panel show/hide and view switch is instant (D36); `motion.panel` and similar tokens are inactive proposals (A10).
> - Look: topology and workflows from Live; colours, icons, shapes and type are ours (D44).
> - Layout mechanics follow Blender areas; the default workspace reproduces Live's layout (D27).
> - §5.9 Animations & transitions lives in §12 (R9).

### 5.0 Window & panels
**Behaviour.** One main window. Regions: `ControlBar` (top), `Overview` (Arrangement only), `Browser` (left), `Main` (Session or Arrangement), `Detail` (bottom; Clip, Device, or both stacked), `Info` + `StatusBar` (bottom). Every region can be shown/hidden by a key and an MCP call, and resized by its divider; sizes persist per project and per user. Default keymap follows Live's functional bindings (§2.10); every action is remappable.
**Data model.** Panel layout is *user-local* view state, not CRDT project data (D14); collaborators' panel state is never synced, only presence (what they look at).
**UI.** Region sizes come from `design/tokens.json` `layout.*` (filled by R1 measurement). Divider drag is 1:1, 0 ms. Show/hide uses the `motion.panel` token (R9); reduced-motion = 0 ms.
**MCP.** `ui.panel.set(id, visible, size)`, `ui.panel.get()`, `ui.view.focus(id)`; every panel and divider is a node in the UI tree (D13).
**Tests.** MCP test toggles every panel in all combinations and checks no overlap / min sizes; screenshot golden per state.

### 5.1 Session view
Tracks × scenes grid of clip slots; one clip per track; launch/stop per slot, track and scene; global launch quantization; follow actions; scene tempo/signature; Arrangement Record captures launches; Back to Arrangement. Armed slots show a tempo-synced pulse until their quantize point (`motion.launch-pulse`, beat-synced). Track width resizable down to launch-buttons-only.

### 5.2 Arrangement view
Linear lanes; track headers on the right with inline mixer; Overview strip; Follow with auto-pause on edit; grid narrow/widen/triplet/snap/fixed-adaptive; zoom (Z/X/H/W, ⌘-scroll); automation lanes under each track; optional mixer at bottom. Clips can carry automation items (§5.8).

### 5.3 Browser
Sidebar (Collections, Library, Places) + list + preview; tags, filters, similarity search; tempo-synced preview; drag to any lane, slot or chain. All items addressable via MCP (`browser.search`, `browser.load`).

### 5.4 Detail view
Clip and Device views stackable; full-height toggle; left property panels foldable; editor tabs Notes / Audio / Lanes. Selection drives content.

### 5.5 Device chain
Horizontal chain; MIDI FX → instrument → audio FX; fold per device; racks with chains and macros; one click flips rack to node view (D12, §6).

### 5.6 Mixer
Per track: meter (peak+RMS), volume, pan (stereo/split), mute, solo, arm, sends (pre/post), track delay, perf meter; available in Session and Arrangement; sections toggle individually.

### 5.7 Piano roll (beyond Live)
- Note model: pitch, start, length, velocity, release velocity, **chance**, **velocity range**, **operators** (repeat n + velocity curve, occurrence condition, recurrence mask ≤ 16 loops), **per-note expression curves** (micro-pitch ±48 st, gain, pan, timbre, pressure, any mapped parameter) for **every** instrument; MPE / MIDI 2.0 per-note output where the target supports it, else rendered to channel-rotated MIDI.
- Lanes under the grid: velocity, chance, any expression, any CC — all use the shared lane engine (§5.8).
- Context: ghost notes from any selected tracks/clips (read-only, tinted), multi-clip editing without the 8-clip limit, edit any layer's lanes.
- Harmony: clip/project scale; snap-to-scale on entry (toggle), shading, fold to scale; chord stamp + chord progression helper; strum/arp as non-destructive transforms (§MIDI tools).
- Tools: draw, paint (series), slice along a line, time handles (stretch/compress a selection in time, Logic-style), legato, quantize with strength/swing.
- **Tests:** MCP scripted edits produce exact note JSON; golden-MIDI export.

### 5.8 Automation & envelopes (beyond Live)
- **One lane model** (`Lane{target, kind: absolute|relative|modulation|expression|shaper, points[], items[]}`) used by track automation, clip envelopes, CC, per-note expression and shaper lanes (D17).
- Point → segment shape: `linear | hold | slow | fast-start | fast-end | bezier(tension −1…1)`; ⌥-drag bends a segment, ⌥-drag on a point bends both neighbours; Insert Shape (sine, tri, saw, square, ramp, ADSR, random) tempo-synced.
- **Automation items**: clip-like objects on a lane; pooled (edit one, all copies change) or unique; loopable; generator option (LFO/shape) that can be baked.
- **Modes** per track + global override: Off, Read, Touch, Latch, Latch-Preview, Write, Trim (relative). Manual override → "re-enable" indicator (Live behaviour kept).
- Relative lanes stack on absolute (Trim). Modulators (LFO, envelope follower, step, random, note expression) attach to any parameter and draw as an overlay on its lane.
- Session clips record automation into their own items (Bitwig-style).
- **Engine:** sample-accurate evaluation (R3); lanes compiled to RT-safe segment tables, no allocation on audio thread.
- **CRDT:** points keyed by stable IDs + fractional time; concurrent edits merge per point; live-write by one user locks that lane for others with presence colour (R6 to confirm).
- **MCP:** `lane.list/get/set_points/insert_shape/add_item/set_mode`.

### 5.9 Animations & transitions (with R9)
Direct manipulation (drag, draw, scrub, divider) is always 0 ms. Panel show/hide, view swap, detail stack/unstack, rack⇄node flip use R9 motion tokens, are interruptible and respect reduced motion. Tempo-synced feedback (launch pulse, metronome) is beat-locked, not time-locked.

---

## 6–7. Racks, node view & built-in devices

**Source:** [R7](research/R7-fx-suite.md) · **Decisions:** D12, D16–D19, D45, A7, A9

> **Overridden since the report:**
> - The chain↔node flip is instant (D36); animated flip is proposal P-M1 (R9).
> - M1 ships the EQ in zero-latency mode (D45).

### §6 Racks & node view (D12)

#### Behaviour
- Every device slot holds either a device or a **rack**. A rack contains **chains** (parallel paths) of devices and racks, nesting without limit. It has up to **16 macros**, plus a chain selector (zones for key, velocity, chain-select value) for instrument and drum racks.
- **One click (and a key command) flips a rack between Chain view and Node view.** Both views edit the same object. The flip animates node positions from their chain-layout positions (motion tokens from R9).
- Node view adds what chains can't express: arbitrary audio edges (feedback only through an explicit delay node with ≥ 1 block of latency), side-chain edges into any device's side-chain input, **modulation edges** (LFO, envelope follower, shaper curve, MIDI, macro → any parameter), and utility nodes (split by band/M-S/L-R/transient, mixer, gain, delay).
- A graph that is a pure series/parallel structure (every split/mixer pair is well-nested) shows in both views. If an edit in node view breaks that, the rack is marked **graph-only**. Chain view then shows it as one collapsed "graph" block and asks before flattening (we never convert silently).
- Macros: each macro has a name, a 0–1 value, and a list of mappings `{param, min, max, curve}`. It also has stored **variations** (snapshots of all macro values) and randomise with per-macro excludes.
- Rack presets save the whole subtree. The goodizer (§7.6) is one.

#### Data model (CRDT-ready for R6, D14)
Everything is maps keyed by stable IDs (ULID). No arrays with positional meaning except fractional-index sort keys, so concurrent inserts merge.
```
Rack {
  id, kind: audio_fx|instrument|drum|midi_fx, name, color
  nodes:   Map<NodeId, Node>
  edges:   Map<EdgeId, Edge>
  macros:  Map<MacroId, Macro>          // ≤ 16, order by `sort: FracIndex`
  variations: Map<VarId, {name, values: Map<MacroId, f32>}>
  io:      { in: NodeId, out: NodeId, sidechain_in?: NodeId }
  view:    { mode: chain|node (per-user, presence, NOT synced), graph_only: bool (derived) }
}
Node {
  id, type: device|rack|split|mixer|gain|delay|mod_source|io
  device?: DeviceInstance               // for type=device
  rack?: RackId                         // nested
  chain?: { chain_id, sort: FracIndex } // chain-view placement hint
  pos: {x, y}                           // node-view placement (LWW register)
  bypass: bool, mute: bool, solo: bool
}
DeviceInstance { kind: builtin|vst3|au|clap|native3daw, uid, version,
                 params: Map<ParamId, ParamValue>, state_blob?: BlobRef }
ParamValue = f64 (normalised 0..1, LWW register) | enum index | bool
Edge  { id, from: {node, port}, to: {node, port}, kind: audio|sidechain|mod|midi,
        amount?: f32 (mod depth, bipolar), polarity? }
Chain { id, name, color, sort: FracIndex, selector_zone?: {lo, hi, fade_lo, fade_hi},
        volume, pan, mute, solo }      // a chain = split→…→mixer path, metadata on the split port
Macro { id, name, sort, value: f32, mappings: Map<MapId, {param: ParamRef, min, max, curve}> }
ParamRef = { node: NodeId, param: ParamId }   // stable across views and moves
```
Conflict rules (proposed to R6): parameter values and positions are LWW registers. During a gesture, a user's drag holds a **soft lock** (presence) so that others see it move rather than fight it. Deleting a node deletes its edges (a tombstone on the node hides dangling edges on merge). Two concurrent edges that create a cycle without a delay node are both kept but **flagged invalid**. The engine ignores the later one (by Lamport time) until someone resolves it.

#### Engine
- The rack compiles to a flat, topologically sorted processing list off the audio thread and swaps in lock-free (R3). Parallel chains sum in a mixer node with per-chain gain. Each chain gets PDC compensation for latency (the linear-phase EQ, look-ahead limiter).
- Modulation is evaluated per block, with **sample-accurate** segments where a source asks for it (shaper, envelope). It is applied in the normalised domain and clamped. Parameter smoothing: 5–20 ms one-pole per param, set per parameter by the device.
- Feedback edges need a delay node of ≥ 1 block (cycles are otherwise rejected at compile time).

#### UI
Chain view = Ableton-like device chain with a chain list and macro strip (R1 layout, our own art, D6). Node view = canvas with ports, pan and zoom, auto-layout on first flip. Mod edges are drawn as animated dashed wires whose phase shows the modulation value. The bypass state is the same widget in both views.

#### MCP (D13)
`rack.get(id)` → full graph JSON (same schema as above). `rack.add_node`, `rack.connect`, `rack.disconnect`, `rack.set_param`, `rack.map_macro`, `rack.set_view`, `rack.flatten`, `rack.save_preset`. Resource `3daw://rack/{id}` with change notifications.

#### Tests
Round-trip chain→node→chain is identity for series/parallel racks (property test, 10k random racks). Compile rejects cycles without a delay. Golden: the goodizer preset renders the same in chain and node view. CRDT: two replicas doing concurrent add/move/delete reach the same graph (with R6).

### §7 Built-in devices (D16)

All devices: Zig, no allocation or locks in `process`, f64 state where it matters, parameter list with normalised values plus display units. Each has its own **golden test** (reference render + analytic invariants, as in §4) and an MCP description of its parameters. Built-in art is ours (D6).

#### 7.1 Delay
- Modes: stereo (independent L/R), ping-pong, mid/side. Time is synced (1/64–8 bars, dotted and triplet) or free (1 ms–5 s).
- Feedback 0–110 % with a soft clip in the loop. Filter in the loop (HP + LP, SVF, resonant). Optional modulation (rate/depth, chorus-like). Optional "tape" mode: changing the time changes pitch (variable read speed) rather than causing a crossfade jump.
- Ducking (the delay's own input as side-chain, threshold/amount/release), freeze (infinite feedback, input muted), width, dry/wet with an equal-power option.
- Engine: fractional delay line, cubic interpolation, max 5 s per channel at 192 kHz, allocated at prepare.

#### 7.2 EQ + spectrogram
- **Bands:** up to 24. Types: bell, low/high shelf, low/high cut, notch, band-pass, tilt shelf, flat tilt, all-pass. Cut slopes 6–96 dB/oct plus brickwall (linear phase only). Shelf slopes 6–24 dB/oct. Frequency 10 Hz–30 kHz, gain ±30 dB, Q 0.025–40.
- **Placement per band:** stereo, left, right, mid, side.
- **Dynamic per band** (bell, shelves, tilt; any phase mode): range ±30 dB, threshold (with auto-threshold "learn"), attack, release, ratio, internal (band-shaped detector) or external side-chain, side-chain listen. A **spectral dynamics** option per band (STFT-domain ducking of only the resonant bins inside the band) is v2.
- **Phase modes:** *zero latency* (min-phase, analog-matched top octave); *natural phase* (min-phase plus short FIR phase correction toward the analog prototype, low latency); *linear phase* (single FIR of the whole curve, resolution low/medium/high/max = 2k/4k/8k/16k taps at 48 kHz, latency reported to PDC).
- **Auto-gain:** keeps the integrated BS.1770 loudness of output equal to input (slow, measured on the program, with a static fallback estimate from the curve for silent passages). Output gain ±36 dB, output pan, polarity.
- **Analyser:** pre/post/side-chain spectrum, range 60/90/120 dB, tilt 0–4.5 dB/oct (default 4.5), speed, freeze, peak hold. **Collision view**: where this EQ's spectrum masks another track's spectrum (that track picked from a list; needs a cross-track analysis tap).
- **Built-in spectrogram:** a toggle turns the analyser area into a scrolling spectrogram (time × frequency, log frequency axis, dB colour ramp from design tokens). Pre/post/difference. Click a hot spot to create a band there. The same view is available on audio clips in the timeline (R4 renders it).
- **EQ match:** capture a reference spectrum (track, file or clip region), fit up to N bands to the difference with a smoothing amount.
- **Extras:** solo band (band-pass audition), gain-Q interaction, sketch-to-bands, piano-key frequency readout, 2× oversampling option, and optional per-band saturation "character" (v2).
- **Engine:** static bands = TDF-II biquads (f64). Moving or dynamic bands = SVF/TPT. Coefficient changes are smoothed per sample or crossfaded. Linear-phase FIR is redesigned off the audio thread on edit and crossfaded in over 20 ms.

#### 7.3 Compressor + side-chain
- Feed-forward, log-domain gain computer (Giannoulis et al. 2012). Threshold, ratio 1:1–∞ and negative ratios (≤ −1 for "over-compression" effects), soft knee 0–24 dB, attack 0.01–500 ms, release 1–5000 ms plus **auto-release** (program-dependent dual time constant). Hold, look-ahead 0–20 ms (reported to PDC). Detector: peak, RMS (window), or blend. Stereo link 0–100 % and M/S mode.
- **Side-chain:** internal or external (any track/bus/rack edge), side-chain EQ (HP, LP, bell with listen), side-chain gain, **listen**. MIDI trigger option (gate from notes) for pumping.
- Character styles are different detector/release curves, not emulations of named hardware (D6). Upward expansion range. Parallel mix. Output with auto make-up (BS.1770 estimate). Displays gain-reduction meter and a scrolling waveform with GR overlay.
- A multiband variant (3–4 bands, Linkwitz-Riley crossovers, linear-phase crossover option) shares the core. The goodizer needs it.

#### 7.4 Pitch correction (D18)
- **v1 engine:** pYIN detection (frame 2048 at 48 kHz, hop 256; voiced probability + HMM-smoothed f0) → correction curve → Rubber Band realtime shifter (formant preserve on, "crisp" options per material). Both are GPL (AGPL-compatible) and vendored as source behind a C ABI shim. Rubber Band builds with KissFFT/vDSP, **never IPP**.
- **Controls:** key + scale (incl. chromatic and custom note mask), **retune speed** 0–400 ms (0 = hard-tune), humanise (slows retune on sustained notes), flex-tune (only correct when near the target), formant shift ±12 st, transpose, MIDI input (target notes from a MIDI track or live keyboard), vibrato add/remove, note bypass per scale degree. Reports its latency (≈ pYIN look-ahead + shifter) to PDC. A **low-latency tracking** mode (YIN only, no HMM) is for live input.
- **Graphical mode (lanes):** offline pYIN over the clip → editable note blobs on the timeline (pitch, drift, vibrato, formant per note), rendered by Rubber Band offline in its highest quality. This is the "beyond Live" piano-roll-style editing from §5.7.
- **v2:** our own Zig detector/shifter (PSOLA for monophonic, phase-vocoder fallback), tuned for the classic hard-tune step sound. Same parameters, so presets carry over. Golden tests compare v1 and v2 within a pitch-error tolerance (cents) rather than per sample.

#### 7.5 Shaper engine: lanes + device (D17)
- **One curve type** (experiment `curve.zig`): looping breakpoints `{x beats, y 0..1, tension}`, segment shapes (curve via tension, hold/step, sine, triangle, saw, plus random/S&H generator segments). Loop length 1/64 bar–16 bars, or free in ms. Grid snap, swing, per-curve phase offset, and **smoothing/declick** (0–20 ms, plus lookahead pre-smoothing for steps).
- **Targets (modules):** volume (linear/dB scale), pan (constant power), width (M/S), **filter** (SVF LP/HP/BP/notch/peak, curve drives cutoff on a log scale, resonance), **time-remap** (read position within a window), drive (wave-shaping amount), crush (bit/rate), noise (gated noise layer), pitch (via the pitch engine), and *any device parameter* (the curve becomes a mod source in the rack graph).
- **Bands:** each module can run on low/mid/high bands (Linkwitz-Riley split) or on M/S. This matches the ShaperBox-class feature level, not its look.
- **Triggering:** free-running (transport sync), retrigger on MIDI note, on audio transients (side-chain), or by **pattern slots**: 12+ stored curves per module, switched live by MIDI notes or automation. This is the Gross Beat-class performance model (D6: own UI).
- **Time-remap rules:** the device runs live, so the read position must be ≤ "now" (clamped; experiment-verified). Window up to 4 bars, with a ring buffer allocated at prepare. Reverse/scratch needs the window to fill first. Jumps crossfade over 1–5 ms; cubic interpolation. *Lanes* render from the clip source on disk, so any curve is allowed (reverse, look-ahead stutter), and there is optional pitch-preserving remap via Rubber Band offline.
- **As a timeline lane:** a shaper lane attaches to a clip (moves with it) or a track (follows the arrangement). It is drawn and edited like automation (same pen tools as §5.8), shows the loop as repeated ghosts, and can be "unrolled" into ordinary automation. Internally a lane = a shaper device instance pinned to the track/clip, clocked by the clip or track beat position.
- **Data model:** `ShaperCurve {id, length_beats | length_ms, points: Map<PtId, {x, y, tension, shape}>, smoothing, phase}` (points are a map; ordering comes from x, so concurrent point inserts merge cleanly). `ShaperModule {target, curves: Map<SlotId, ShaperCurveId>, active_slot, mix, band}`.
- **Golden:** volume + pan + time-remap is bit-exact against the reference (§4). Filter and pattern switching are next.

#### 7.6 Sound-goodizer (D19)
- A **rack preset** built only from our devices: input gain → 3-band multiband compressor (crossovers 120 Hz / 2.5 kHz, ratios 2–4:1, auto-release) → soft saturation (tanh-ish waveshaper, 2× oversampled, mix) → tilt/air shelf → true-peak limiter (−1 dBTP ceiling, 1.5 ms look-ahead) → auto-gain to input loudness.
- **One macro "Amount" 0–100 %** maps to: multiband thresholds (−0 → −24 dB), saturation drive/mix, air shelf +0 → +3 dB, limiter input +0 → +8 dB, all via curves tuned so that 0 % is transparent (null test < −90 dBFS) and 100 % is loud and dense. A small "Mode" selector (A/B/C = different crossover/ratio sets) is the only other control. Auto-gain is on by default so "louder" never wins an A/B on its own.
- Users can open it into the normal rack (chain or node view, D12) and edit anything. It is then a normal rack.
- **Tests:** 0 % null test; 100 % true-peak never above the ceiling on the golden input; monotonic loudness increase over macro sweep (before auto-gain).

## 8. Plugin hosting

**Source:** [R5](research/R5-plugin-hosting.md) · **Decisions:** D8, D11, D41, D42, D46

> ### 8 Plugin hosting (D8, D11)
>
> #### Behaviour
> - Browser → Plug-ins lists VST3, AU, CLAP and native 3DAW plugins from one catalog. The first launch scans the default folders (`/Library/Audio/Plug-Ins/{VST3,Components,CLAP}`, `~/Library/Audio/Plug-Ins/…`, `/Library/Audio/Plug-Ins/3DAW`). Later launches rescan only changed bundles (mtime + version).
> - Scanning runs in a separate scanner process, one plugin at a time, with a 30 s timeout. A plugin that crashes or hangs while being scanned goes on a **blocklist**, with reason and date, shown in the browser with "Retry". Scan progress is non-blocking: the app is usable while it runs.
> - The same plugin installed in several formats appears once, with a format badge. The preferred format is CLAP > VST3 > AU, and the user can override it per plugin.
> - Dropping a plugin on a track inserts a device. Its editor opens in the detail panel's plugin slot, or floating (user setting). Sandboxed plugins always open their editor floating.
> - A per-device **Isolation** setting: *In-process* (default) · *Sandbox (shared)* · *Sandbox (per vendor)* · *Sandbox (own process)*. When a sandboxed plugin crashes, its device shows "Crashed — Reload", passes silence, and the session keeps playing. When an in-process plugin crashes the app, the next launch names the plugin and offers "Reopen with <plugin> sandboxed / disabled".
> - Plugin latency is compensated automatically (PDC) on every path, including sends and sidechains. The device header shows its latency in samples and ms. The mixer shows the total compensation.
>
> #### Data model (CRDT-safe, D14)
> - `DeviceInstance { kind: vst3|au|clap|native, uid, format_uid (VST3 class id | AU type/subtype/manufacturer | CLAP id), name, vendor, version, isolation, buses: [{dir, role: main|sidechain|aux, channels}], params: Map<ParamId, f64 normalized>, state: StateRef }` (shared with R7's `Node.device`).
> - Third-party state is an **opaque blob**. It is stored content-addressed like media (iroh-blobs, D15), and the CRDT holds only `StateRef {hash, size, format}` as a last-writer-wins register. Native plugins with `com.3daw.crdt-state` store a key→value map that merges per key.
> - Automatable parameters are referenced by the format's stable parameter id (VST3 ParamID, AU parameter id, CLAP `clap_id`), never by index.
> - The plugin catalog and blocklist are per machine (not in the project). A project that references a missing plugin keeps the device as a placeholder that holds the state and parameters, and offers to substitute.
>
> #### Engine
> - **VST3/AU** go through `libtdaw_pluginhost` (C ABI over JUCE 9 `juce_audio_processors_headless`, no JUCE UI). **CLAP and native** plugins use the Zig CLAP host. Both sit behind one Zig `PluginInstance` interface: `prepare / process / latency / tail / params / state / editor`.
> - Threads:
>   - create, destroy, prepare, state and editor calls run on the main thread;
>   - `process()` and param changes in the event list run on the audio thread;
>   - JUCE's MessageManager lives on the main thread and is pumped by the app's run loop.
> - `process()` gets caller-owned channel pointers and a preallocated event list, and never allocates on our side. The engine runs one silent warm-up block after `prepare`, before the device goes live.
> - Latency: read after `prepare`. Change notifications (VST3 `restartComponent`, AU property listener, CLAP `latency.changed`/`request_restart`) arrive as atomic flags. The main thread rebuilds the graph's compensation delays and swaps the graph lock-free (§2). A CLAP plugin is deactivated and reactivated around latency changes.
> - Tail: `tail_seconds` decides when an idle device may sleep and how long offline renders run past the end.
> - Sandbox (`3daw-plughost` process): it loads the same shim/CLAP host and exchanges audio and events through shared memory. Its audio thread is realtime and joined to the engine's Audio Workgroup, and is woken by a bounded spin and then a semaphore. A missed deadline outputs silence for that block, never a wait. Measured hand-off: 0.2 µs median, 0.5 µs p99.9. Pipes (1.5 ms p99.9) are not allowed on this path.
> - Offline render sets `setNonRealtime(true)` / CLAP `render` mode, so plugins may use higher-quality paths.
>
> #### UI
> - Plugin editors are native child views (NSView/HWND) placed as **siblings** of the WebGPU view inside a container content view. They are never inside the layer-hosting Metal view (§4). Our UI does not draw over them. The detail panel reserves the editor's reported size and follows its resize requests.
> - Native 3DAW plugins have no native view. Their UI is a widget subtree that our renderer draws, themed by `tokens.json`.
> - A generic parameter editor (sliders from param info, grouped by the plugin's param groups) is always available, also for plugins without an editor and for sandboxed plugins (docked).
>
> #### MCP (D13)
> - Tools:
>   - catalog: `plugins.scan`, `plugins.list {format?, query?}`, `plugins.blocklist`;
>   - devices: `device.insert {track, plugin_uid, index}`, `device.remove`;
>   - parameters: `device.params.list`, `device.params.get/set {param_id, normalized|text}`;
>   - state: `device.state.get/set` (base64);
>   - editor and runtime: `device.editor.open/close`, `device.isolation.set`, `device.latency`.
> - Resources: `3daw://plugins/catalog`, `3daw://devices/{id}`.
> - Native plugins add their own namespaced tools through `com.3daw.mcp` (`<plugin-key>.<verb>`), served by the same server and run on the UI thread.
> - Screenshots include native plugin editors through window-level capture when an editor is open.
>
> #### Tests
> - Golden cross-format: Surge XT Effects as VST3 and AU, bit-identical. CLAP against VST3 bit-identical from the second block on.
> - PDC: for every plugin in the test set, reported latency = measured impulse delay, and the mixed output of the compensated graph nulls (≤ −120 dBFS, R8 threshold).
> - Crash: a scanner child that segfaults or hangs → blocklist entry and the host stays alive. A sandboxed process killed during playback → silence for that device, transport keeps running, "Reload" restores it.
> - State: get → set → get is byte-identical, and the render after the round trip nulls.
> - pluginval at strictness ≥ 5, out of process, on every native 3DAW plugin in CI (R8).
> - All of the above are driven through MCP (`device.insert`, offline render, compare) per §10.
>
> #### Experiment
> `experiments/R5-plugin-hosting/`. One Zig binary hosts VST3 + AU (JUCE shim) and CLAP (native) offline. Results are in `docs/research/R5-plugin-hosting.md` §4.
>
> #### Open
> See R5 §6.

## 9. Multiplayer

**Source:** [R6](research/R6-multiplayer.md) · **Decisions:** D14, D15, D37, D38, A5

> **Overridden since the report:**
> - Cursor smoothing (80 ms) is a motion proposal under D36 until decided.
> - Running our own public relays needs Jorik's go (outward-facing).

> Proposed. Replaces the §9 stub in `docs/SPEC.md` when accepted.

### 9 Multiplayer  ← R6 (D14, D15)

#### Behaviour
1. **Share:** `Share…` in the title bar (or MCP `collab.share`) opens the session and shows a link like `3daw://join/<ticket>`, with a copy button and a QR code.
   - The link holds an iroh endpoint ticket (endpoint id, relay URL, direct addresses), the project id and a **join secret**.
   - Roles: *editor* (default) or *listener* (read-only).
   - Revoking a link rotates the secret.
2. **Join:** opening the link, or `File ▸ Join…` and pasting it, connects. The joiner receives the project snapshot, then live updates.
   - The arrangement is usable as soon as the document is in. Clips whose media has not arrived show a hatched placeholder with progress (§9.6).
   - Peaks arrive first, so waveforms draw before the audio does.
3. **Everyone edits at once.** There is no locking. Every edit applies locally at once and merges by the rules in §9.3.
4. **Presence:**
   - Each peer has a coloured cursor (playhead-relative position in the arrangement, pointer in the device view) and an outlined selection, both in their colour.
   - Peer avatars sit in the title bar. Clicking one **follows** that peer's view.
   - A knob being dragged by someone else shows their colour ring and name, and moves live.
   - Tokens come from R9: cursor at 30 Hz, 80 ms linear smoothing, 8 presence colours (`hash(user id) mod 8`), outline-only selection.
5. **Transport sync:**
   - Play, stop and locate are shared by default; "Solo transport" detaches you.
   - Tempo and time signature are document values.
   - The playhead position is presence data, and the other peers' engines align to it.
6. **Offline and leave:** every peer holds the whole project. Peers can drop and rejoin, and edits made offline merge on reconnect. A session keeps going without its original host if any connected peer re-shares.

#### Data model
- **Document:** one Loro document per project, saved as `project.loro` plus `updates/*.loro` (R10 §11.1).
- **M1 Entities:** tracks, clips, devices, rack nodes and edges, macros, lanes and sends are **mergeable maps keyed by ULID**, with named fields.
  - Create children with `ensure_mergeable_*` so two peers creating the same child concurrently merge instead of one side's content disappearing.
- **M2 Order:**
  - Track order uses one `MovableList` of track ids, so concurrent moves never duplicate.
  - Ordering inside a container (chains, clips by time) uses a fractional-index `sort` field or the value itself (R10).
  - Hierarchies (track groups, racks nested in racks) use `LoroTree`, which never forms a cycle under concurrent moves. This is tested: the later move is ignored.
- **M3 Leaf items:** automation points, notes, warp markers and shaper curve points are **plain immutable values in a map keyed by id**, e.g. `{t, v, curve}`.
  - Editing one replaces the entry (LWW per item).
  - Concurrent inserts never collide. Read order is by `t`.
  - This rule cuts file size about 3× and load time about 2× compared with one container per item (R6 bench).
- **M4 Scalars:** parameter values, names, colours, mute/solo, tempo and similar are LWW registers. Ties break by Lamport clock, then peer id, so every peer resolves the same way.
- **M5 Not stored in the document:**
  - Presence, drag previews, view state (scroll, zoom, chain vs node view per R7), meters and the playhead.
  - These live in an `EphemeralStore` with a 30 s timeout.
- **M6 Media and opaque blobs:**
  - Audio files, precomputed peaks (R2), plugin state (R5) and samples are content-addressed by **BLAKE3** (the same hash as iroh-blobs and R10's `media/<blake3>.<ext>`).
  - The document stores only `{hash, size, format}`.
- **M7 Graph validity:** concurrent rack edges that form a delay-free cycle are both kept. The engine ignores the later edge by Lamport order and the UI flags it (R7).
- **M8 History:**
  - The project file keeps full history, which gives version browsing and "restore to…" for free.
  - When history exceeds 4× the state size, or on `Save Clean Copy`, a **shallow snapshot** compacts it.
  - Joiners receive a full snapshot by default, or shallow on slow links.

#### Conflict rules for realtime parameters
- **P1 Drag (gesture in progress):**
  - The dragging peer's engine applies values locally right away.
  - The same values stream as ephemeral `drag/<param path> = {v, user, t}` at ≤ 60 Hz, throttled.
  - Remote engines apply the newest preview by timestamp with parameter smoothing, so everyone hears the move.
  - Previews never enter history or the undo stack.
- **P2 Release:** exactly one committed LWW write with the final value. Then the drag key is deleted.
- **P3 Two people on one knob:** both may drag; no hard locks.
  - While both drag, each hears their own drag locally and sees the other's ring.
  - After both release, the committed LWW value wins everywhere, so the result is deterministic.
  - The UI shows a 1 s "⇄ Ana" badge on the knob to the peer whose value lost.
- **P4 Automation recording:** recorded points are batched into one commit every 100 ms, as M3 leaf items. Two people recording the same lane both keep their points.
- **P5 Modulation and macros:** macro *value* follows P1–P2. Macro *mappings* are entities (M1).

#### Undo in a shared document
- **U1** Each peer has its own undo stack (Loro `UndoManager`). **Undo reverts only your own changes, never another peer's.**
- **U2** One user gesture = one undo step: group commits per gesture, including multi-object edits and a whole knob drag.
- **U3** System commits (barriers, probes, migrations, MCP agents running under their own identity) carry origin `sys:*` and are excluded from undo.
- **U4** If another peer has deleted or changed the target of your undo, the undo reapplies only your own delta. Undoing a change to a deleted object is a no-op. Undo followed by redo leaves the document unchanged.
- **U5** The undo stack is in memory per session. Persistent history is browsed through versions (M8), not undo.

#### Transport (iroh)
- **T1** iroh 1.x with an ALPN per protocol:
  - `3daw/collab/1`: document and presence sync frames HELLO(vv), UPDATE, EPH, RESYNC.
  - `iroh-blobs`: media.
  - `3daw/mcp/1`: remote MCP with a scoped token, per R8. Agents appear as presence peers.
- **T2** Authentication and roles:
  - Each install has a persistent iroh secret key, which is its device identity.
  - A joiner proves it holds the join secret in a first-frame handshake (HMAC over both endpoint ids).
  - Listeners' UPDATE frames are rejected.
  - Each peer validates incoming ops: ops from an unauthenticated peer are never imported.
- **T3** Topology:
  - Full mesh of up to 8 editors. Each peer re-broadcasts imported frames, which is idempotent.
  - Peers learn about each other through presence and dial each other.
  - Larger listen-only audiences go through iroh-gossip later.
- **T4** Discovery and relays:
  - Default is n0 DNS/pkarr plus relays during development.
  - Release builds default to **3DAW-run `iroh-relay` and `iroh-dns-server` instances**, unmodified upstream MIT/Apache. Relay URLs can be set in Preferences so self-hosters can use their own.
  - Same-LAN sessions use mDNS lookup and never need a relay.
  - Before printing a ticket, the app waits for `Endpoint::online()` so the ticket includes the relay URL.
- **T5 Threading:**
  - Networking and merges run on the collab runtime and the control thread (R3), **never on the audio thread**.
  - Parameter changes reach the engine through the same lock-free queue as local edits.
  - The UI polls `c3d_changes()` (or gets an event) once per frame.

#### Media sync (§9.6)
- **S1** On record or import, the file is hashed (BLAKE3) and added to the local blob store. The clip's `media` field holds the hash.
- **S2** A peer that lacks a referenced blob fetches it from any peer that has it, in this order: peaks first, then audio for clips near the playhead, then everything else.
  - Transfers are verified (BLAKE3/bao) and resume by range.
  - Content addressing de-duplicates across projects.
- **S3** Recording while others are connected: audio streams to peers as a growing blob after the take finishes. Live audio monitoring is out of scope here (Audiomovers-style streaming is a separate feature).

#### Engine
No document merges on the audio thread. A merge produces a parameter or graph diff that is pushed through the existing graph-update path (R3), with the same allocation rules as a local edit.

#### UI
Covers presence cursors, selection outlines, avatar row with follow mode, knob rings, the share dialog, the join dialog, media progress placeholders and a "Collaborators" panel listing peers, roles, connection type (direct or relay) and RTT. Motion and colours come from `design/tokens.json` (R9).

#### MCP (D13)
- **Tools:** `collab.share {role}`, `collab.join {link}`, `collab.leave`, `collab.peers`, `collab.follow {peer}`, `collab.revoke`.
- **Resource:** `collab://presence`.
- **Agents:** an agent driving 3DAW over MCP edits under its own peer identity and colour.

#### Tests
- **Convergence harness:** N in-process or multi-process peers apply random concurrent op scripts (property-based), then assert identical canonical JSON. The experiment's `run.sh` is the seed of this harness.
- **Golden conflict cases:** the eight cases in §4.2 of R6.
- **Partitions:** drop, reorder and delay frames; kill and rejoin a peer; edit offline, then merge.
- **Performance gates:** remote op apply < 50 µs; a 200-track project loads in < 100 ms; commit → remote p99 < 5 ms on LAN.
- **MCP UX test:** two app instances, agent A drags a knob, and agent B's screenshot shows A's ring.

#### Experiment
`experiments/R6-multiplayer/`: Zig ↔ `libcollab` (Rust: Loro + iroh). Two processes converge in 10/10 runs; p50 0.4 ms; media fetched by hash at 69 MB/s on loopback.

#### Compatibility between 3DAW versions (R32, D185)
From the release with the version handshake on, any two 3DAW builds share a session and edit together; an older build never deletes or rewrites what a newer one made. Builds from before the handshake are refused with a message.

**How it works**
- **Handshake (CAPS, frame 6):** right after AUTH both peers send protocol range, compatibility epoch, schema id (BLAKE3 of the declared rules), app version, build and capabilities, and nothing else moves until both pass. Overlapping protocol ranges and the same epoch go on; otherwise both send REFUSE (frame 7) and say who must update. A peer whose first frame is not CAPS is a pre-handshake build: an old guest receives only a small notice document (its title and a chat message ask it to update), an old host is refused by the new guest before anything is sent.
- **Declared schemas:** each peer writes its full rule set into the document (`schema:<id>`, `idx:schema`) before any of its data leaves it. A receiver checks keys it knows with its own rules, and keys, entity kinds, order lists and enum values it does not know with the declared rules of the other builds; declared data is kept untouched and passed on. Only data that no build declared is repaired, and never while a joiner catches up.
- **Placeholders:** a track, clip, MIDI clip or device holding a value this build does not know (a new device kind, a new enum value) shows as "Needs a newer 3DAW". It plays silence (devices pass audio through) and can be moved, reordered or deleted, but not edited or duplicated (`core.Project.apply` returns `error.Foreign`).
- **Saving:** `project.json` (format 10) has `min_reader`; a build opens any file whose `min_reader` is not newer than its `format_version`. Keys and enum values it does not know are written back as read (placeholders whole, except where moved). Document keys it does not know travel as an entity's `"loro"` object and are decoded by a build that knows them. In a session, `project.loro` keeps everything as well.
- **Status:** the status line shows every peer's version, marks older and newer ones and hints who should update.

**Rules for contributors**
1. **Add, never redefine.** A new field gets a default. It syncs by itself (reflection); add it to the JSON mirror in `project_file.zig` with a default too. Never rename a field or enum value, reuse a name, or change a field's type, unit or meaning: remove and add a new name instead. Old names are kept readable.
2. **New enum values** go at the end; older builds show the owner as a placeholder.
3. **New entity kinds:** add to `schema.Kind`, the rules specs and `KINDS` in `lib.rs`; new order lists to `BASE_LISTS` (validate.rs) and `SUBS` (lib.rs). Older builds keep them in the document but not in their `project.json`.
4. **Numbers keep their range.** Widening or narrowing an existing key's range, or changing an int to a float, is a change of meaning.
5. **Fixed-size blobs** only grow at the end. **Presence** appends fields and raises its version byte; readers accept higher versions and ignore the tail.
6. **New wire frames** are ignored by older peers. A frame or rule that peers must understand raises `PROTO_MAX` (lib.rs); raise `PROTO_MIN` only to drop old builds.
7. **When to bump:** additive schema changes need no bump (the schema id changes by itself). Bump `COMPAT_EPOCH` (lib.rs) when an existing field keeps its shape but changes meaning, or for rule 4; mixed sessions across epochs are then refused. Bump `format_version` for any `project.json` change, and `min_reader_version` only when older readers would misread the file even with unknown data kept.
8. **Test it:** extend `src/collab/compat_kit.zig` with the kind of change you made. The R32 unit tests run it in-process; `zig build test-compat` (part of `zig build test`) runs the pre-handshake commit and a simulated newer build against this tree as separate processes.

**Limits**
- Pre-handshake builds can only be refused, not upgraded. An old guest's join "succeeds" into the notice document; the host is never touched.
- Placeholders exist for tracks, clips, MIDI clips and devices. An unknown enum value on another kind (an automation point, a note) is kept in the document, but that build shows and plays the default value until someone edits it.
- In an older build, a new entity kind lives only in `project.loro`, not in its `project.json`. The R27 history folder of a newer build is not covered.

#### Open
See R6 §6.

## 10. MCP, SDK & automated testing

**Source:** [R8](research/R8-mcp-testing.md) · **Decisions:** D13, D43, A8

> **Overridden since the report:**
> - Localhost needs **no token** (D43). Host/Origin loopback checks stay. Scoped tokens apply to remote (iroh) access.
> - The UX runner checks motion against active tokens only; all are instant (D36).

### 10.1 Behaviour
- Every 3DAW instance (GUI or `--headless`) starts an MCP server at launch. Settings → MCP shows its state, connected clients with their scopes, and an off switch.
- A connected agent shows as a **collaborator with a presence colour and cursor** (D14 presence). Injected input is visible and attributable, and the user can revoke the client from the presence chip.
- Clients that ask for `input`, `project:write` or `engine` scopes get a one-time Allow/Deny prompt (remembered per client name and key). Dev mode and `--headless` skip the prompt.
- Long operations (offline render, export, analysis) report MCP progress and cancel when the client closes the request stream.

### 10.2 Architecture & threads
- **MCP I/O thread(s):** socket accept, HTTP, JSON parse and serialise, base64/PNG encode. These threads never touch project, UI or engine state.
- **UI thread:** owns the project model and widget tree. Each frame it drains the MCP mailbox **after OS input and before animation and layout**, within a budget of **≤ 2 ms or 32 jobs per frame**; the rest waits for the next frame.
  - The mailbox is bounded (256). When full, the tool returns `isError` "busy".
  - After layout, the UI thread publishes an **immutable read snapshot** (tree + project revision) by atomic pointer swap. Read-only tools answer from the snapshot without waiting for a frame.
- **Audio thread:** never runs MCP code and never sees MCP locks or allocations.
  - Engine tools become the same commands the UI sends over the lock-free UI → audio queue (§2).
  - Meters and transport state come from the existing audio → UI rings.
  - An MCP call can never make the audio thread do more than a UI click would.
- **Worker pool:** offline render, export, golden compare and screenshot encode.

### 10.3 Transport & security
- **Streamable HTTP**:
  - bound to `127.0.0.1` (and `[::1]`) only, default port 7480, falling back to an ephemeral port;
  - endpoint `/mcp`; protocol versions `2026-07-28` (stateless, `server/discover`) and `2025-11-25` (initialize);
  - JSON responses for short calls, an SSE response stream for calls with progress;
  - `subscriptions/listen` for `ui://tree`, `project://` and `engine://transport` change notifications.
- **Discovery file** `<app-support>/3DAW/mcp/<pid>.json` (mode 0600): `{url, token, pid, version}`. It is deleted on exit.
- **Auth:** a per-launch 128-bit bearer token is required on every request. Host and Origin must be loopback, otherwise 403. Token comparison is constant-time.
- **Scoped tokens** for mods and remote: `project:read`, `project:write`, `ui:read`, `input`, `screenshot`, `engine`, `render`, `test`, `fs:project`. A minted token carries a subset of these and an optional expiry.
- **stdio:** `3daw mcp` is a bridge that finds (or launches, with `--launch`) an instance through the discovery file and proxies stdio ↔ HTTP. `3daw --headless --mcp-stdio` serves stdio directly for CI.
- **Remote:** the server is never bound to a non-loopback interface. Remote agents connect as an iroh peer (D15) and present a scoped token. *(Proposal; see §6.)*
- **There is no tool that runs arbitrary code.** Extensibility comes from mods (§10.7).

### 10.4 Tool & resource catalogue
Names follow `namespace.verb`. Schemas are defined once in `sdk/mcp-schema.json`, from which the Zig dispatch, docs and a TypeScript/Python client are generated (the TouchDesigner OpenAPI lesson).

| Namespace | Tools (selection) | Scope | Annotations |
|---|---|---|---|
| `project` | `get` (tree: tracks, clips, devices, racks), `find`, `create_track`, `create_clip`, `set` (any model path), `delete`, `undo`, `redo`, `transaction` (batch, one undo step) | project:* | write tools `destructiveHint` where they delete |
| `engine` | `transport` (play/stop/record/locate/loop/tempo), `get_meters`, `set_param` (sample-accurate at a beat position), `render_offline` → WAV resource link, `listen` (short `audio/wav` content for the model) | engine, render | |
| `ui` | `get_tree` (root, depth, visible_only, since_revision), `find` (role/name/id pattern), `act` (semantic: press, toggle, select, set_value, focus, scroll_into_view, open_view), `wait_idle`, `get_motion_log` | ui:read, input | |
| `input` | `pointer` (move/down/up/drag along a timed path), `wheel`, `key` (with modifiers), `text` | input | events enter the OS input queue, tagged `source:mcp` |
| `screen` | `screenshot` (window or node id, `max_size`, png/webp) from the last presented frame | screenshot | readOnly |
| `test` | `clock` (real / virtual: freeze, step N frames), `golden_audio`, `golden_image`, `run_flow` | test | dev/headless only |
| `design` | `get_tokens`, `set_reduced_motion`, `set_theme` | ui:read | |
| `mod` | `register_tool`, `register_panel`, `list` | mod | |

Resources:
- `ui://tree` and `ui://tree/{id}`
- `project://current` and `project://track/{id}`
- `engine://transport`
- `design://tokens`
- `render://{job}.wav`

### 10.5 UI-tree schema (`3daw.ui-tree/1`)
```json
{ "schema": "3daw.ui-tree/1", "revision": 1234, "frame": 98765, "time_ms": 812345.2,
  "window": { "w": 1728, "h": 1117, "scale": 2.0 }, "focus": "arrangement.track.3", "animating": false,
  "root": { "id": "app", "role": "window", "name": "3DAW", "children": [ … ] } }
```
Node fields:
- `id` — stable dotted automation id, built from model ids, not from labels or positions. For example `arrangement.track.{trackId}.clip.{clipId}`. It is never localised.
- `role` — an ARIA-style vocabulary: window, toolbar, panel, button, toggle, slider, knob, listitem, track, clip, device, rack, chain, node, lane, breakpoint, menu, menuitem, textfield. It maps to macOS AX and Windows UIA.
- `name` — the localised label, plus an optional `description`.
- `bounds` and `visible_bounds` — logical px, window space.
- `states` — `visible`, `enabled`, `focused`, `pressed`, `checked`, `selected`, `expanded`, `armed`, `soloed`, `muted`.
- `value` — `{current, min, max, unit, display}` for sliders, knobs and params.
- `actions[]` — what `ui.act` accepts on that node.
- `model` — a link to `project://…` when the widget shows a model object.
- `virtual` — for virtualised lists: `{total, first, count}`. Off-screen items are reached with `scroll_into_view`.

### 10.6 Testing
**Golden audio** (`tests/golden/<name>.{wav,json}`):
- The engine renders offline and deterministically: fixed seeds, denormals flushed, a fixed render block size per run.
- Matrix: {44.1, 48, 96} kHz × {32, 256, 1024, random} blocks.
- Pass criteria:
  - length and latency are exact (PDC);
  - null residual peak **≤ −120 dBFS** for our Zig DSP on the same platform;
  - **≤ −90 dBFS** across platforms and SIMD paths;
  - third-party plugins use a spectral criterion: per-band STFT magnitude delta ≤ 0.1 dB.
- `--bless` rewrites the goldens, with the render parameters and build hash stored in the `.json`.
- Plugins (ours and R5's host) also pass pluginval at strictness ≥ 5 out of process.

**UX workflow runner** (`tests/flows/*.flow.json`, run by `3daw-test` over MCP, headless in CI):
- Each step is one of `act`, `input`, `expect` (tree predicate), `expect_motion` or `snapshot`.
- `expect_motion` checks the motion log entry against `design/tokens.json`: token name, easing name, and duration within [declared, declared + 1 frame] under the virtual clock, or + 2 frames + 2 ms under the real clock.
- Built-in rules run on every flow:
  - input feedback lands in the same frame;
  - no animation blocks input;
  - reduced motion ⇒ every non-instant duration is 0 except `view` opacity (R9);
  - audio- or pointer-bound visuals never appear in the motion log;
  - first pixel ≤ 1 frame after input.

**Image snapshots:** per-node screenshots compared with ΔE ≤ 2 per pixel and ≤ 0.1 % of pixels differing.

**CI:** `zig build test` (unit) → `zig build e2e` (MCP flows, golden audio) on macOS arm64 per PR.

### 10.7 Mods
- **v1: a mod is an MCP client**, in any language, with a `mod.json` manifest: name, version, entry command, requested scopes, and UI panels it draws through `mod.register_panel` (declarative widget JSON rendered by our UI, never arbitrary pixels).
  - 3DAW launches enabled mods as child processes and passes each a scoped token in the environment.
  - Mods may `mod.register_tool` to add MCP tools, which are namespaced `mod.<name>.*` and executed by the mod.
- **v2: in-process WASM** (WAMR or wasm3) for per-frame scripts and custom widgets. It uses the same capability scopes as host functions.
- **Native 3DAW plugins (D11)** may register MCP tools through the host API. These run on the UI thread and are never called from `process()`.
- **What mods may not touch:**
  - the audio thread (except DSP plugins through the plugin API);
  - files outside the project folder and their own data folder;
  - the network (unless granted `net`);
  - other mods' tools;
  - settings for MCP, security or the presence of other users.

### 10.8 Tests (for this section)
- `experiments/R8-mcp-testing` e2e (31 checks) moves to `tests/mcp/`.
- Add later: a mailbox-overflow → "busy" test; a test that an audio-thread xrun count is unchanged under a 1 kHz MCP call storm; a token-scope denial test.

### 10.9 Milestone 1 subset (D21)
Before M1 ships:
- `server/discover`, `ui.get_tree`, `ui.act`, `input.pointer`, `screen.screenshot`, `ui.wait_idle` and `get_motion_log`;
- `project.get`, `create_track`, `create_clip` and `set`;
- `engine.transport`, `render_offline` and `set_param` for the one built-in FX;
- one golden-audio test (that FX device) and one flow (record → play a clip).

## 11. File formats & export

**Source:** [R10](research/R10-formats.md) · **Decisions:** D20, D47

> **Overridden since the report:**
> - Video export goes through Blender (D47), not FFmpeg.

### 11.1 Native project format `.3daw`

#### Behaviour
A project is a folder `Name.3daw/` (a bundle on macOS) that the user saves, moves and shares as one item. "Save" never blocks: the CRDT document is written continuously (debounced 1 s, then fsync), so the app has no "unsaved changes" state. "Save a Copy" makes a full snapshot. "Collect & Share" writes a single-file `Name.3dawz` (zip, store-only) with all media. A shared session (D14/D15) uses the same document, so joining a session and opening a file are the same code path.

#### Data model
```
Name.3daw/
  project.loro        Loro snapshot (shallow, history trimmed by policy) — the source of truth
  updates/*.loro      append-only incremental updates since the last snapshot (compacted on open)
  media/<blake3>.<ext>  immutable, content-addressed audio/video/MIDI sources (= iroh-blobs hash)
  peaks/<blake3>.pk   waveform summaries min/max/rms at 256 and 65 536 frames/point (R2 idea)
  index.json          derived, human-readable: format version, app version, tempo, track list,
                      media manifest (hash → original name, frames, rate, channels). Never read as truth.
  exports/            default export destination (not synced)
  local/              per-user, not synced: view state, window layout, presence prefs, undo cursors
```
Document schema (Loro containers; all entities are maps keyed by ULID, ordering uses fractional-index `sort` strings, R7's rack model is embedded as is):
```
root{ format: 1, tempo_map{points:Map<Id,{tick,bpm,curve}>}, meter_map{points:Map<Id,{tick,num,den}>},
      tracks: Map<TrackId, Track>, scenes: Map<SceneId,{name,sort,tempo?,meter?}>,
      locators: Map<Id,{tick,name}>, main: Track, media: Map<Blake3,{name,frames,rate,channels}> }
Track{ kind audio|midi|group|return|main, name, color, sort, parent?: TrackId,
       mixer{ volume, pan, mute, solo, sends: Map<ReturnId,{amount,pre}> , output },
       rack: Rack (R7), clips: Map<ClipId, Clip>, lanes: Map<LaneId,{sort,name}> (takes),
       slots: Map<SceneId, ClipId>, automation: Map<ParamRef, Envelope> }
Clip{ kind audio|midi, lane?, tick, length, offset, loop{on,start,end}, name, color, gain, mute,
      audio?{ media: Blake3, warp{mode, markers: Map<Id,{frame,tick}>}, fades{in,out,curves}, pitch },
      midi?{ notes: Map<NoteId,{tick,dur,key,vel,rel_vel,prob,enabled, expr?}> },
      envelopes: Map<ParamRef, Envelope> }
Envelope{ points: Map<Id,{tick,value(normalised f64),curve}> }   ParamRef = "<nodeId>/<paramId>"
```
Conflict rules follow R6/R7: scalar fields are LWW registers, maps merge by key, and deletes are tombstones. Notes and automation points are map entries keyed by id, never list indices, so concurrent edits never shift each other. Time is **i64 ticks, 705 600 per quarter note**. Audio-domain positions are source frames.

#### Engine
The engine never reads the file. It receives an immutable compiled snapshot of the document (R3's lock-free graph swap). Export renders use the same offline-render path as the engine (R3), so an export always matches playback, sample for sample.

#### MCP
`project.open/save_copy/collect`, `project.get_doc` (JSON view), `project.media.list`, `import.als`, `export.als`, `export.audio`, `export.midi`. Every option in 11.3 is an argument, so MCP and UI cover the same set (D13).

#### Tests
Round trip: doc → snapshot → doc must be identical. Two-peer merge golden test (with R6). Media hash check on open. Corpus test: every `.als` in the fixture corpus imports without error.

### 11.2 Ableton `.als` interop (D20)
- **Import**: gunzip and stream-parse the XML. Map tracks, groups, returns, mixer, sends, arrangement/take/session clips, notes (incl. probability, velocity deviation, MPE), warp markers (`SecTime`→frames, `BeatTime`→ticks), fades, automation (resolved via `AutomationTarget` ids), locators, scenes, tempo and meter automation. Third-party VST3/AU plug-ins load with their saved state blobs (R5). Ableton built-in devices map to the nearest 3DAW device where one exists, otherwise to a **placeholder** that keeps the source XML. Media is hashed into `media/`. Missing files go to a relink list. Ableton Core Library content is never copied.
- **Export**: *patch mode* for sets that came from `.als` (the original tree is kept and patched, lossless for untouched parts). *Generate mode* for native projects (third-party plug-ins plus audio/MIDI only; our devices are rendered to audio or left out, and the user is warned). Generated sets must pass "open in Live and read back" in CI on a dev machine before the feature ships.
- Reference implementation and golden data: `experiments/R10-formats/als_dump.py --json`.

### 11.3 Audio export (Live 12 parity + more)
| Option | Values | Note |
|---|---|---|
| Source | Main · All tracks individually (incl. groups, returns, main) · Selected tracks · one track · **Stem groups** (user-defined bundles, beyond Live) | file name = `<project>-<track>` |
| Range | Start, length (default whole project or time selection), **Render as loop** (tail wraps to start) | |
| Processing | Include returns + main FX (per-track renders) · Mono · Normalize (peak, or **LUFS target**, beyond Live) · write peaks file | |
| Sample rate | 22.05, 32, 44.1, 48, 88.2, 96, 176.4, 192 kHz | SRC: r8brain (or soxr) |
| PCM | WAV (RF64 when > 4 GB, BWF timestamp), AIFF, FLAC · 16 / 24 / 32-float bit | own Zig writers + libFLAC |
| Dither | none · rectangular · triangular (default) · three noise-shaped levels (our own curves and names, D6) | only when reducing bit depth |
| Compressed | MP3 (our own MPEG-1 Layer III encoder, `src/io/mp3.zig`, no LAME; CBR 128–320, 320 default; VBR not yet) · Opus · Ogg Vorbis | |
| Video | when video clips exist: FFmpeg (LGPL build) with platform H.264/HEVC encoders, audio muxed as AAC (platform) or PCM | no x264 |
| Realtime | forced realtime render when external hardware I/O devices are in the graph | |
| Bounce | bounce track/group in place, bounce to new track, paste bounced audio | same render path |
Every render passes a golden test against the engine's playback. Null test: render minus playback ≤ −140 dBFS before dither.

### 11.4 MIDI export (beyond Live)
Clip → SMF type 0 or 1. Selection of clips → one SMF. **Arrangement → SMF type 1 with one track per MIDI track**, plus tempo and meter maps and locators as markers. PPQ 960 (ticks are rounded, and a warning is shown when rounding changes a note). MPE is written as per-note channels.

## 12. Design system & motion (incl. §5.9)

**Source:** [R9](research/R9-ux-motion.md) · **Decisions:** D23, D24, D26, D28, D29, D35, D36, D44, A10

### 5.9 Animations & transitions  (← R9; D36 governs; D12, D14, D24)

**Behaviour**
- **D36: motion is almost none.** Every everyday UI change is instant (`motion.duration.instant` = 0). This covers hover, press, menus, overlays, panels, view switches (Session/Arrangement, Device/Clip), area split/join, the rack↔node view switch, track fold and lane add/remove.
- Audio-bound visuals (playhead, meters, waveforms drawn while recording, follow-scroll) are drawn at their true position every frame. That is rendering, not animation.
- Pointer-bound visuals (drag, scroll, zoom, scrub, value drags) track the pointer 1:1.
- Every input gets visible feedback in the frame it is handled.
- Timed states are not animation, and they switch on and off instantly:
  - tooltip delay (`interaction.tooltip.delay`)
  - presence name-chip linger
  - peer edit outline (`presence.edit.flash`)
  - idle dim
- Adding any animation requires its own numbered decision. Candidates are P-M1…P-M7 (R9 report, section 3a). An adopted animation must never block input, has no overshoot, and Reduce Motion sets it to 0.
- **Rack↔node view (D12):** an instant switch. Each device and chain box keeps its identity and its stored node position, so the user can find it by name and colour. P-M1 is the proposed animated version.
- **Presence (D14):** remote cursors jump to each 30 Hz update (P-M2 proposes 80 ms smoothing). Presence never scrolls, zooms or switches your view.

**Data model.** Node-view positions are project data (CRDT, R6/R7). Reduce Motion is a per-user preference and matters only once an animation decision exists.

**UI.** Reads `motion.*`, `interaction.*`, `presence.*` from `design/tokens.json`. The app ignores `motion.proposed`.

**MCP (D13).** Because nothing animates, a UI-tree snapshot taken right after an action is already final. `ui.wait_idle` exists for future animation decisions and returns at once today.

**Tests.**
1. Input→first-pixel latency ≤ 1 frame for click, drag start and key.
2. View switch, area split/join and rack↔node switch complete within 1 frame.
3. A token-lint fails the build if any `motion.duration` other than `instant` is non-zero without a decision ID in its `use`.
4. A rack↔node round-trip leaves identical rack state (golden UI tree).

**Experiment.** `design/palette.html`: "Rack ↔ node view" (instant, with opt-in P-M1 preview), "Presence", "Motion" (policy, proposals).

**Open.** Which of P-M1…P-M7, if any, Jorik wants as decisions.

### 12. Design system  (← R9; D6, D9, D10, D23, D26–D29, D35, D36)

**Source of truth.** `design/tokens.json` (semver). The app loads it at start and hot-reloads it in dev. `design/palette.html` renders it live. Token **keys** are stable API for themes and mods. **Values** are user-editable live (D29), through theme files, the settings UI and MCP. Every token change in the repo carries a changelog line with its reason.

**Token groups.**
- `themes.<name>.color.*` (Studio Dark, Studio Light): role-named colours.
  - `surface.*`, `line.*`, `text.*`
  - `accent`, `accent.soft`, `selection.inactive`, `focus.ring`, `drop.target`
  - `area.*`, `workspace.*`, `overlay.*`
  - `waveform.body`, `automation`, `modulation`, `state.*`, `presence.1–8`
  - Never medium-named (D10 sound-media future).
- `themeRules`: `derive` rebuilds accent-dependent colours when the accent is changed (D29). `checks` lists the contrast and ΔE rules, run on every theme edit as warnings.
- `clipColors` (16), `waveform` (D28: default `spectrum`; presets spectrum, heat, ice, clipTint, solid; custom 2–8-stop log-Hz ramps; `"clip"` stops tint from the clip colour), `meter`.
- `type`: Inter / JetBrains Mono, base `sm` = 11 px (D35), tabular numbers.
- `scale` (D35): `ui.zoom` 75–200 % globally and `area.zoom` 75–200 % per area, multiplied together and snapped so 1 px lines stay crisp. Content zoom (time, pitch) is separate.
- `space`, `radius`, `size`: `hit.min` 16 visible, `hit.target` 24 hit area, `hit.edge` 6, focus ring, presence outline.
- `area` (D27): header 22, 1 px borders, no gaps, 10 px corner hotspots, min 120×48, workspace tabs 24.
- `overlay` (D26): glass parameters and ⌘K / drawer sizes.
- `density`: compact/default/comfortable row and track sizes.
- `interaction`, `presence`, `motion` (D36/A10: every `duration` is 0; inactive `proposed` block holds R9 values).

**Rules.**
1. **Flat where you work (D26):** panels and areas are opaque, separated by 1 px `line.divider`, with no shadows, gradients or blur. Glass (`overlay.glass` + blur/vibrancy, `overlay.border`, `overlay.shadow`, `overlay.radius`) appears only on overlays: ⌘K palette, menus, context menus, browser drawer, tooltips. With OS Reduce Transparency on, overlays become opaque `surface.panel`. Overlays are non-modal: no scrim, and Esc or click-away closes them.
2. **Areas (D27):**
   - Any area can be split from a corner hotspot (guide in `area.split.guide`) or joined across a border (the area being removed is shaded with `area.join.shade`).
   - Each area has a header with an editor-type picker. Any editor can go in any area.
   - Dragging a divider resizes neighbours 1:1. Double-click a divider to equalise.
   - Ctrl/Cmd+Space maximises the area under the pointer.
   - Workspace tabs hold whole layouts. The default workspace reproduces Live's layout (D10).
   - Layouts are per-user unless saved into the project.
3. **Waveforms (D28):** audio clips draw frequency-coloured waveforms by default. Each slice is coloured by its spectral centroid through the active ramp on a log-Hz scale, over `waveform.body`. The clip colour stays in the title strip. Users choose a preset, a custom ramp or solid clip colour, per project or per clip. The engine supplies a per-slice centroid with the waveform overview data (R3/R4).
4. **Editable colour (D29):** every colour token can be edited live. Changing `accent` rebuilds the `themeRules.derive` colours. Edits that break `themeRules.checks` show a warning and are never blocked.
5. **Type & zoom (D35):** 11 px Inter base. Type never shrinks with density. UI zoom and area zoom scale every size token, including hit areas.
6. **Density:** Ableton-baseline density is the default. Chrome stays desaturated, and colour is spent on content and state. Track headers hide controls by priority as height shrinks.
7. **Hit targets:** visible ≥ `hit.min`, hit area ≥ `hit.target` via padding (split evenly between close neighbours), `hit.edge` for lines.
8. **Four distinct states:** keyboard focus (`focus.ring`, outside), own selection (`accent.soft` + `accent` edge), selection in an unfocused panel (`selection.inactive`), peer selection (presence colour outline only).
9. **Contrast:** text ≥ 4.5:1. Indicators ≥ 3:1. Presence colours ≥ 20 ΔE76 from semantic colours.
10. **Motion (D36):** see 5.9. Instant unless a decision says otherwise.
11. **Originality (D6):** no third-party icons, art or trade dress. Ableton parity is at the level of panel function, drawn with our own tokens.

**MCP.**
- `design.get_tokens` returns resolved tokens for the active theme, zoom and density.
- `design.set_token {key, value}` makes a live edit (D29), runs the checks and returns warnings.
- The UI tree reports node state (`focused`, `selected`, `selected_inactive`, `peer_selected_by`, `area_id`, `editor_type`).

**Tests.**
- Token schema validation, plus the D36 lint (no non-zero durations without a decision).
- Contrast/ΔE script over both themes and after a random accent pick.
- Palette loads with 0 console errors.
- Golden screenshots of the palette for both themes × 3 densities × zoom 75/100/200 %.

## 13. Milestones
- **M1 (D21, D45):** Zig CoreAudio engine (R3) · Dawn window with arrangement timeline (R4) · record + play audio clips · built-in EQ, zero-latency mode (R7) · MCP control of all of it (R8) · golden-audio + UI tests in CI.
- **M2 candidates:** plugin hosting (R5) · two-machine co-editing (R6) · shaper lanes + device (R7) · `.als` import (R10) · ⌘K with sounds (R11).
- Later: pitch correction, Windows, video via Blender (D47), show control (D48).

## 14. Sounds & licences

**Source:** [R11](research/R11-sound-libraries.md) · **Decisions:** D32, D33, D34

### Behaviour
- **Sources.** A sound *source* is a plugin module. v1 ships `local` (user folders and packs, e.g. Sonniss GDC; files are never bundled), `openverse` (no login) and `freesound` (optional login). Settings › Sounds lists the sources with on/off, login state and quota left.
- **⌘K.** Typing a query shows local actions first (instant). Sound results stream in under a **Sounds** group as each source answers. Sounds are ranked local library → logged-in Freesound → Openverse, and duplicates are removed by landing-page URL, preferring the direct source. Each row shows name, author, duration, licence badge (`CC0`, `BY`, `BY-NC` …, with a warning tint for NC/SA and red for ND/unknown), source and BPM/key when known. ↑/↓ moves through results; **auditioning follows the selection** (preview starts on select, stops on leave, no motion per D36). ⏎ imports into the selected track at the playhead. ⌥⏎ adds to the browser's Favourites.
- **Filter chips / syntax:** `lic:cc0`, `lic:commercial` (CC0/BY/PD only), `dur:<2s`, `bpm:120`, `src:freesound`, `similar:` (Freesound, logged in).
- **Browser area editor "Sounds"** (D27): the same search with a result list, waveform image, licence panel (author, link, licence text summary, attribution line) and pack/related tabs.
- **Preview in project key/tempo.** A toggle ("Sync") previews at the project tempo, using the source's BPM when given, otherwise our own onset/tempo estimate on the preview, warped by the engine's time-stretch. Pitch-shifting to the project key uses the detected root (Freesound `note_name` or our own estimate). Detected values are shown as estimates and editable.
- **Drag to timeline.** Dragging a result creates a clip at once with the preview file and a "fetching original" badge. When the original arrives (Freesound login), the clip's media is swapped sample-exactly (same length after resample), and the undo history treats it as a single step.
- **Licence check at import.** Importing an `ND` or `unknown` sound asks once ("cannot be modified / licence unknown — import anyway?"). NC/SA import silently but show the badge.
- **Export (D34).** Every export (audio, stems, `.als`, project) writes `<name>.credits.md` and `<name>.credits.json` next to the output, listing every sound used (directly or inside frozen or resampled clips) with title, author, link, source and licence. Sounds with no attribution obligation are listed too. If any used sound is NC, SA, ND, unknown or still preview-quality, a single warning sheet lists them grouped by reason, with actions *Replace…*, *Remove*, *Export anyway*. Override sets a per-export flag that is written into the credits JSON. Commercial-release presets (e.g. "Master for distribution") fail on NC until overridden.
- **Attribution to services.** About › Credits states "Sound search powered by Openverse and Freesound" (Openverse terms).

### Data model
Per project, CRDT-safe (D14): `sounds: Map<SoundRef, SoundRecord>`, where clips reference a `SoundRef` instead of copying the metadata.
```
SoundRecord {
  ref: "freesound:274775" | "openverse:<uuid>" | "local:<sha256>"
  source, source_id, upstream            // openverse items keep their upstream (freesound/jamendo/wikimedia)
  title, author, author_url, page_url
  licence { id (SPDX-style: CC0-1.0, CC-BY-4.0, CC-BY-NC-4.0, Sampling+-1.0, PDM-1.0, LicenseRef-Sonniss-GDC-2.0, UNKNOWN),
            url, attribution, noncommercial, sharealike, noderivs }
  quality: preview | original
  media_sha256, fetched_at, est { bpm?, root? }, user_override?: { reason, by, at }
}
```
Records are append-only per ref. Replacing media keeps the same ref and updates `quality` and `media_sha256`.

### Engine
Preview playback goes through the normal audition bus (not the audio thread's allocation path). Decoding and stretching happen on a worker, and the engine receives a ready buffer via the lock-free command queue (R3). Network, decode and licence work never run on the audio thread.

### UI
The licence badge uses tokens `licence.ok`, `licence.credit`, `licence.warn`, `licence.block` (R9 to add). Overlay transparency follows D26 (⌘K is an overlay). Everyday UI has no animation (D36).

### MCP (D13, D32 — every palette action is a tool)
- `sounds.search {query, sources?, licence?: "any"|"commercial"|"cc0", duration?, bpm?, page?} → [{ref, title, author, licence, duration, preview_url, bpm?}]`
- `sounds.preview {ref, sync?: bool, stop?: bool}` (audition bus)
- `sounds.import {ref, track?, position_beats?, quality?: "preview"|"original"} → {clip_id}`
- `sounds.licence {ref} → SoundRecord`
- `project.credits {format: "md"|"json"} → text` and `project.licence_check → [{ref, severity, reasons}]`
- `sounds.sources → [{id, enabled, logged_in, quota_left}]`
- Resource: `3daw://project/sounds` (the record map).
Mod-supplied sources register through the native plugin API with the same interface:
```
SoundSource { id, display_name, needs_login,
  search(q, filters, page) -> Result[], preview(ref) -> url|bytes,
  fetch(ref, quality) -> file, normalise_licence(raw) -> Licence, terms_url }
```

### Tests
- Golden licence-normaliser table (Openverse codes, Freesound names, CC URLs, Sampling+, PDM, ND, garbage → block).
- MCP workflow: search → import → export, then assert the credits file contents and that the warning sheet appears for an NC fixture.
- Recorded-HTTP fixtures per source (no live network in CI).
- Dedupe of the same Freesound sound arriving through two sources.
- The preview→original swap keeps clip length and undo as a single step.

### Experiment
`experiments/R11-sound-libraries/` (Openverse verified live, Freesound path untested without a key).

## 15. Video export via Blender (D47)  ← open
3DAW renders audio and sends it plus timeline markers to Blender, driven over its Python API (add-on / separate process). Needs a thread: Blender version range, VSE vs compositor, how picture is supplied, round-trip of edits.

## 16. Show control: MIDI for lasers and lights (D48)  ← open
Output lanes for MIDI (and possibly DMX/Art-Net, OSC, ILDA) synced to the timeline, written in Zig. Needs a thread: which protocols, timing accuracy, existing laser software that takes MIDI.
