# R35: Complete-DAW Core Engine & OSS Reuse Engineering Specs

Thread R35 · 2026-12-18 · pure engineering spec (no code modified, no builds run, no deps fetched) · prepared for both **Antigravity** and **Claude** to build upon cleanly · turns [R30](R30-open-source-daws.md) & [R33](R33-sota-oss-specs-and-reuse.md) into concrete, file-level, R32-safe implementation blueprints.

---

## 0. Shared Build-On Protocol & Invariants (Read Before Editing Code)

Any agent (Antigravity or Claude) implementing a spec in this document **must** follow these exact codebase invariants:

1. **R32 Append-Only Schema Rules (MANDATORY for every `core.Project` / `Track` / `Clip` / `Device` change):**
   - Only add new fields with **inert defaults** (missing keys decode to default; existing projects sound identical).
   - Never rename, reuse, or redefine existing field names or enum tags.
   - Fixed-size binary blobs (`SpecimenSlot`, `ExprCurve`, `ParamAddr`) may only grow at the tail with dual-length decode in `src/core/schema.zig`.
   - Every new entity kind must be updated in **all five places**:
     1. `src/core/project.zig` (struct + `Command` + `apply` + `deinitLists`/`cloneLists` if track-owned),
     2. `src/core/schema.zig` (`Kind`, `project_skip`/`track_skip`, `diff`, `materialize`, `canonical`, `rules`, `overlay`),
     3. `src/core/history/doc.zig` (`globalKind()` / `parentKey()`),
     4. `src/collab/src/lib.rs` (`KINDS` array; plus `SUBS` if track-owned ordered list),
     5. `src/io/project_file.zig` (JSON mirror struct + **bump `format_version`** from `9` → `10+`).
   - Note: Adding fields/entities does **not** break R27 `nodes.log` / `refs.bin` binary storage (`persist.zig`), because op batches are self-describing map/key/value records.
2. **Audio-Thread RT Safety (`zig build test-rt`):**
   - `src/engine/build_part.zig` runs `test-rt` under `DYLD_INSERT_LIBRARIES=librtcheck.dylib` (`TDAW_RT_STRICT=1`). Zero `malloc`/`free`, zero mutexes, zero syscalls, zero logging inside `processCycle`.
   - Offline OSS shims (Matchering, Auto-EQ, Audacity MIR & repair) run strictly on `App.Long` worker threads, never on the audio thread.
3. **Cross-Target & WASM Hygiene:**
   - `src/core`, `src/dsp`, `src/io`, `src/engine` compile into `wasm32-wasi` (`zig build web`) and Linux/Windows (`zig build ports`).
   - Native C/C++ shims follow `src/link/build_part.zig` (Pattern A: static lib compiled at `.ReleaseFast` + `haveSdk()` + `available: bool` stub) or `src/plugins/build_part.zig` (Pattern B: `dlopen` dylib via `src/platform/dl.zig`).
4. **Gate Rules:**
   - **Part 1 specs** implement **already-approved decisions (`D39`, `D181`, `D183`, `D184`)** — still wait for the owner's go-ahead to start each build thread and get explicit OK before downloading any external source tarball/binary (HANDOFF Rule 5).
   - **Part 2 specs** require the owner's architectural go-ahead on [R33 §7](R33-sota-oss-specs-and-reuse.md#L198-L206) before building.

---

# PART 1 — Build-Ready Specs for Already-Decided R30 Items (`D181`, `D183`, `D184`)

## Spec 1A: DAWproject Import & Export (`D181`)

**Target file:** `src/io/dawproject.zig` (exported from `src/io/root.zig`, tested by `zig build test-io`).
**Licence:** Bitwig `Project.xsd` spec is **MIT**; `openDAW/packages/lib/dawproject` (AGPL-3.0, same licence as 3DAW) may be consulted for edge cases with credit (`D183`).

### 1A.1 Reusable Primitives to Refactor First
- **Shared XML pull parser (`src/io/xml.zig`)**: Extract `als.Xml` (`src/io/als.zig:369-478`) and add a `.text: []const u8` token event (DAWproject `metadata.xml` uses element text like `<Title>…</Title>`, whereas Live `.als` uses attributes only). Keep `als.zig` calling the exact same zero-alloc parser.
- **ZIP I/O**: Read `.dawproject` with Zig 0.16 stdlib `std.zip` + `std.compress.flate`; add a ~150-line pure-Zig ZIP writer (`src/io/zip_write.zig` — local headers, stored entries for WAVs, deflate for XML, central directory + EOCD) so export has zero C deps and works in WASM too.

### 1A.2 Exact Schema Mapping (`Project.xsd` ↔ `core.Project`)

| DAWproject XML (`project.xml` / `metadata.xml`) | 3DAW `core.Project` Target (`p.apply(gpa, cmd)`) | Notes / Edge Cases |
|---|---|---|
| `metadata.xml` `<Title>` | `Project.name` | Truncate cleanly to `Name` (48 B) |
| `<Transport><Tempo value="…"/><TimeSignature numerator="…" denominator="…"/>` | `set_tempo`, `set_meter` (and Spec 2B tempo map once landed) | Warn in `Report` if tempo automation exists before Spec 2B |
| `<Structure><Track contentType="audio\|notes\|hybrid" name color>` | `add_track` (`.audio`/`.midi`, `.normal`/`.group`/`.ret`/`.main`) | Nested `<Track>` → `set_track_parent`; `ensureMain(&p, gpa)` |
| `<Channel audioChannels volume pan mute solo><Sends><Send target volume type="pre\|post">` | `set_track_gain`, `set_track_pan`, `set_track_mute/solo`, `set_send` | Convert linear gain → dB; map `pre`/`post`; warn if `audioChannels > 2` |
| `<Arrangement><Lanes><Lanes track="id"><Clips><Clip time duration playStart fadeInTime fadeOutTime>` | `add_clip` / `add_midi_clip` | Convert seconds or beats (`timeUnit="beats\|seconds"`) → `core.Tick` (`705_600` TPQ); copy audio from ZIP `audio/*` into `project_dir/media/` via `p.addMedia` |
| `<Audio file channels sampleRate duration>` + `<Warps><Warp time contentTime>` | `Clip.warp` (`mode = .complex`, `on = true`) + `add_warp_marker` | Sort markers; clamp negative offsets |
| `<Notes><Note time duration key vel rel>` | `add_note` | `vel`/`rel` (0..1 float) → 0..127 |
| `<Points target="param_id"><RealPoint time value interpolation>` | `add_auto_lane` + `add_auto_point` | Map `linear`→`.curve(0)`, `hold`→`.hold` |
| `<Equalizer>`, `<Compressor>`, `<Limiter>`, `<Delay>`, `<Reverb>` | Native `add_device` (`.eq`, `.compressor`, `.limiter`, `.delay`, `.reverb`) | Map band freq/gain/Q/type, threshold/ratio/attack/release |
| `<Vst3Plugin>`, `<AuPlugin>`, `<ClapPlugin>` + `<State path="plugins/…">` | `add_plugin` + `set_plugin_state` | Write binary state blob to `project_dir/plugins/<hash>.bin`; preserve missing plugins as pass-through placeholders with `Report.plugins` warning |
| `<Markers><Marker time name>` | `add_locator` | Direct mapping to `Project.locators` |

### 1A.3 Public API & Tests
- Mirror `als.zig` / `aaf.zig` exactly: `importDawProject`, `importDawProjectBytes`, `render` (pure in-memory), `exportDawProject`, returning `Result { project, report }` with structured `Counts`, `missing`, `plugins`, `lines`.
- Wire `open_dawproject` / `export_dawproject` into `App.Long` (`src/app/app.zig`) and MCP (`src/mcp/host.zig`).
- **Tests (`D22`)**: Round-trip test (3DAW → `.dawproject` → 3DAW: tracks, audio clips, warp markers, MIDI notes, automation, EQ/Comp, plugin state blobs, locators all match); hostile-input ZIP/XML bounds test (zip-bomb size cap, path traversal `../` rejection, max nesting depth); golden import fixture from Bitwig/openDAW sample `.dawproject`.

---

## Spec 1B: Per-Clip FX (`D184`)

**Decision (`D184`):** Available in *every* workspace layout (including the Live-faithful default), tucked into the Clip Panel so the arrangement stays uncluttered.

### 1B.1 Minimal, R32-Safe Data Model
Instead of inventing a whole new entity kind (which would touch `KINDS`/`SUBS` in `lib.rs` and `doc.zig`), **add one field to `Device`** in `src/core/project.zig`:
```zig
// In Device (src/core/project.zig:284):
clip: Id = none, // none = track chain device; non-zero = attached to Clip.id on this track (D184)
```
- **Why this is architecturally clean:**
  - Inert default `none` → 100% backward-compatible under R32! Existing `Track.devices` chains ignore devices with `d.clip != none`.
  - Automatically reuses `ParamAddr { owner: device_id, param }`, all `fx` parameters, `Device.eq`, `Device.plugin`, automation lanes (evaluated in clip time or song time!), modulators, `EqPool`/`FxPool`/`ShaperPool`/`PluginPool` keyed by `d.id`, and undo/CRDT sync!
  - Ordering among a clip's FX uses their existing relative order in `Track.devices` (`order:devices:<tid>`).
  - Deleting a clip (`remove_clip`) cascades deletion of devices where `d.clip == clip_id`; duplicating/consolidating/splitting a clip clones its `d.clip` devices (with fresh IDs).
  - Bump `project_file.zig` `format_version` (`9 → 10`) and add `clip: ?u64 = null` to `DeviceJ`.

### 1B.2 Engine Execution (`src/engine/graph.zig`, `render.zig`, `sched.zig`)
- **`graph.Clip`**: Add `chain: []const Link`, `eqs`, `fxs`, `shapers`, `plugins`, `clip_lat: u32`, `tail_samples: u64` (compiled from `t.devices` where `d.clip == c.id`).
- **`render.Scratch`**: Add `cbuf: [2][max_block]f32` (32 KiB per worker) — **must not alias `w.alt`**, because `runChain` already uses `w.alt` for out-of-place plugin calls!
- **`renderTrack` (`src/engine/render.zig:738`)**:
  - Fast path (`c.lanes.len == 0 and c.chain.len == 0`): unchanged `r.clipInto(...)`.
  - Isolated path (`renderClipIsolated`): clears `w.cbuf`, renders clip audio into `w.cbuf`, runs `c.lanes` (if any) on clip-relative clock, runs `runChain` on `w.cbuf` (using `w.alt` as plugin scratch), sums `w.cbuf` into `bl`/`br`.
- **Latency & Tails (Critical correctness detail):**
  - **PDC without disturbing track PDC:** If `c.clip_lat > 0`, pre-roll the clip's source read by `c.clip_lat` samples before `c.start` (feeding silence/head into the clip chain before `c.start` so the wet output emerges sample-aligned at `c.start`!). Reset clip FX state on seek/stop.
  - **Tails:** Extend the clip's active render window to `c.end + c.tail_samples` (feeding zeros after `c.end` while the clip's reverb/delay tail rings out).
- **`sched.zig`**: Include clip plugins (`c.plugins`) when collecting plugin serialization dependencies for parallel scheduling.

### 1B.3 UI, MCP & Tests
- **UI**: Collapsible `"Clip FX"` pill/drawer inside `src/ui/clip_view_ui.zig` (hidden when empty, shows device badge count when non-empty — zero clutter in Live-faithful layout). Same rack/device controls as track devices.
- **MCP**: Extend `device_add` / `plugin_add` with optional `clip_id?: Id`.
- **Tests (`D22`)**: Golden null test (Clip FX EQ on single clip == Track FX EQ on isolated track with identical clip, ≤ −120 dBFS); PDC alignment impulse test with linear-phase EQ on a clip; `zig build test-rt` zero-alloc check; undo/redo + clip duplicate/delete cascade test.

---

## Spec 1C: Approved OSS DSP, Mastering & Repair Ports (`D183`, `D39`)

All four items reuse GPL-2+/GPL-3/AGPL-3 code with attribution notices copied into `THIRD_PARTY_NOTICES.md` and `Contents/Resources/licenses/`:

| Feature | Upstream Source & Licence | Target Module & Build Pattern | Thread / RT Rule | Notes |
|---|---|---|---|---|
| **Loudness Assistant Presets** | Ardour `loudness_settings.cc` (public platform targets) | `src/ui/render_ui.zig` + `src/ui/main_meter_ui.zig` (pure Zig; DSP already in `src/dsp/loudness.zig` & `export.encode`) | Export / Offline | Presets: EBU R128 (−23 LUFS / −1 dBTP), Spotify/YouTube (−14 / −1), Apple Music (−16 / −1), Amazon/Tidal (−14 / −1), Club/Loud (−9 / −0.5) + one-click "Measure & Match" on Main |
| **Reference Mastering (`Matchering`) & `Auto-EQ`** | `openDAW` `crates/matchering` (GPL-3.0) & `AutoEq.ts` (AGPL-3.0) | Pure Zig ports: `src/dsp/matchering.zig`, `src/dsp/autoeq.zig` (works on desktop + WASM!) | `App.Long` offline analysis → applies FIR/EQ+Limiter params on Main | Store only mathematical spectral/loudness profile in project (never the reference audio, matching openDAW's privacy rule). Powers `D19` Sound-Goodizer v2 and Main-strip "Master to Reference" |
| **Auto-Tempo on Import (`loop-tempo-estimator`)** | Audacity `au3-music-information-retrieval` (GPL-2.0-or-later, wx-free per R2) | Pattern A static C++ lib (`src/au3dsp/build_part.zig`) OR direct Zig port (`~2.9k` LOC) | `App.Long` / background import worker (never RT) | Returns `{ bpm: f64, confidence: f32, beats_per_bar: u8 }`; feeds clip warp init on browser drop |
| **Spectral Repair (`NoiseReduction`, `ClickRemoval`, Time×Freq Select)** | Audacity `au3-builtin-effects` + `lib-time-frequency-selection` (GPL-2.0-or-later, `D39`) | Pattern A static C++ shim (`src/au3dsp/`, wx stripped as proven in R2) + spectrogram rectangle selection in `src/ui/analysis_ui.zig` / `clip_view_ui.zig` | Offline `App.Long` job → writes new immutable media WAV + undoable clip swap | Passes R2's golden-audio & malloc-audit rules; keeps original clip in R27 history |
| **Groove Imprint (MIDI + Audio Transients)** | `openDAW` `plans/groove-imprint.md` (AGPL-3.0) | `src/core/groove.zig` + `Clip.groove: Id = none`, `Clip.groove_amount: f32 = 0` (`-1..1`, <0 inverts) | Compile-time piecewise-linear tick warp (`graph.zig` / `midi.zig`) | Extracts per-1/16 timing + velocity offsets from MIDI notes or `Track.transients` |

---

# PART 2 — Engineering Specs for R33 Core Engine Milestones & Layer-1 C-ABI Shims
*(Await owner go-ahead on [R33 §7](R33-sota-oss-specs-and-reuse.md#L198-L206) before building any item in Part 2.)*

## Spec 2A: Playback Disk Streaming (`src/io/media.zig`, `src/engine/stream.zig`)

**Problem today:** `MediaStore` loads 100% of every audio clip into RAM as deinterleaved `f32`. A 200-track, 10-minute 48 kHz stereo session consumes ~23 GB RAM.

### Design (Zero-Lock, RT-Safe, Bit-Identical Offline)
1. **Threshold & Hybrid Entry (`src/io/media.zig`):**
   - `pub const stream_threshold_frames: u64 = 1_440_000;` (~30 s at 48 kHz).
   - Short clips & warped clips using non-monotonic random-access jumps stay in `.ram: *const Buffer` (zero overhead, unchanged fast path).
   - Long clips become `.stream: *const StreamSource`: immutable metadata (`id`, `sample_rate`, `channels`, `frames`, `path`, `format`), **plus an immutable RAM pre-roll head buffer** (`head: [2][]const f32`, first `65_536` frames ≈ 1.36 s) so starting playback at `0` or wrapping a loop has **zero disk latency**.
2. **Lock-Free Disk-Reader Thread (`src/engine/stream.zig`):**
   - `StreamPool` (managed by `SlotMap` like `DelayPool`/`FxPool`) allocates `StreamSlot`s on the control thread (one per active streamed clip, ring capacity e.g. `262_144` frames ≈ 5.4 s stereo = 2 MiB/slot, SPSC atomic `read_pos` / `write_pos` / `seek_target` / `seek_gen`).
   - Background `StreamThread` wakes every ~10 ms (or on seek/locate event), reads contiguous PCM blocks from disk (WAV direct `pread`, compressed via cached decoded PCM temp or decoder handle), deinterleaves into `slot.ring`, and advances `write_pos` with `.release`.
   - Audio thread (`render.zig:clipInto`): reads linearly from `slot.ring` with `.acquire`. On buffer underrun (e.g. instant scrub across a huge file before pre-fetch settles), falls back to silence and increments `Engine.Status.stream_underruns` (atomic) — **never blocks, never allocates, passes `test-rt`**.
   - On `TransportCmd.locate` or loop wrap, control thread bumps `seek_gen` and pre-fills target position before/during locate.
3. **Chunked Peak Cache (`src/io/summary.zig`):**
   - Add `summary.buildStreaming(gpa, io, file_path, opts)` reading 65,536-frame chunks instead of allocating `mono[frames]` in RAM, and cache the resulting `Summary` as `project_dir/cache/<media_hash>.peaks`.
4. **Offline Parity (`src/engine/export.zig`):**
   - Offline render calls synchronous chunked reads directly on `StreamSource`, producing bit-identical output to RAM playback (golden null test ≤ −120 dBFS).

---

## Spec 2B: Piecewise-Linear Tempo & Time-Signature Maps (`src/core/time.zig`)

**Problem today:** `Project` has only scalar `tempo_bpm: f64` and `beats_per_bar: u8`.

### Design (R32-Safe, Exact Integration)
1. **Data Model (`src/core/project.zig`):**
   ```zig
   pub const TempoShape = enum(u8) { hold = 0, linear = 1 };
   pub const TempoPoint = struct { id: Id, tick: Tick, bpm: f64, shape: TempoShape = .hold };
   pub const TimeSigPoint = struct { id: Id, tick: Tick, num: u8 = 4, den: u8 = 4 };
   ```
   - Stored on `Project` as `tempo_points: ArrayList(TempoPoint)` and `time_sigs: ArrayList(TimeSigPoint)`, kept sorted by `(tick, id)` identically to `Project.locators` (`locatorSlot`).
   - **R32 inert default:** When `tempo_points.items.len == 0`, everything falls back identically to scalar `Project.tempo_bpm` and `Project.beats_per_bar`!
   - Add `tempo_point` and `time_sig` to `schema.Kind`, `history/doc.zig:globalKind`, `collab/src/lib.rs:KINDS`, `project_file.zig` (`format_version` bump).
2. **Exact Closed-Form Math (`src/core/time.zig`):**
   - Precompile immutable `TempoMap` slice of segments `{ t0: Tick, t1: Tick, s0: f64, bpm0: f64, bpm1: f64 }` at `graph.compile()`:
     - For `.hold` (`bpm0 == bpm1`): $\Delta s = \frac{\Delta t}{\text{TPQ}} \cdot \frac{60 \cdot f_s}{\text{bpm}_0}$ (exact inverse linear).
     - For `.linear` tempo ramp $B(t) = b_0 + \frac{b_1 - b_0}{t_1 - t_0}(t - t_0)$:
       $$\Delta s = \frac{60 \cdot f_s}{\text{TPQ}} \cdot \frac{t_1 - t_0}{b_1 - b_0} \ln\!\left(\frac{B(t)}{b_0}\right), \qquad t(s) = t_0 + \frac{b_0(t_1 - t_0)}{b_1 - b_0}\left(\exp\!\left(\frac{(s - s_0)(b_1 - b_0)\,\text{TPQ}}{60 \cdot f_s (t_1 - t_0)}\right) - 1\right)$$
   - Binary search on `t0` / `s0` gives $O(\log N)$ exact invertible `tickToSample` and `sampleToTick` with zero drift!
3. **Complete Call-Site Audit (all 8 files to update):**
   - `src/engine/graph.zig` (`Graph.tickToSample`, `sampleToTick`, compiled `TempoMap`)
   - `src/engine/render.zig` (playhead advance, loop wrap, warp)
   - `src/engine/automation.zig` (tempo-synced LFO/shaper phase)
   - `src/engine/midi.zig` (MIDI note scheduling)
   - `src/engine/metronome.zig` (bar/beat clicks following `TimeSigPoint`)
   - `src/engine/linksync.zig` (Ableton Link reads instantaneous BPM at playhead)
   - `src/io/als.zig`, `src/io/als_write.zig`, `src/io/aaf.zig`, `src/io/dawproject.zig`, `src/io/smf.zig` (full tempo-track import/export).

---

## Spec 2C: Stereo Recording, Live Audio Monitoring & Multi-Channel Path

**Key discovery from codebase audit:** CoreAudio (`src/engine/engine.zig:1472`) **already deinterleaves up to 16 input channels** into `rt.in_bufs[0..ni]`. All 8 blockers to stereo recording are downstream:

1. `src/core/project.zig:646`: Add `input_channels: u8 = 1` (`1` = mono, `2` = stereo pair `(input, input+1)`, inert default `1` → R32-safe) + extend `set_track_input` command.
2. `src/engine/graph.zig:440`: Propagate `input_channels: u8` onto `graph.Track`.
3. `src/engine/engine.zig:219,1373,1392`: `RecTrack` stores `input_channels: u8`; `pushRec` copies both `inputs[rec.input]` and `inputs[rec.input + 1]` when stereo.
4. `src/engine/record.zig:14-27`: Update `Chunk` to `{ track: u64, channels: u8, n: u16, data: [2][chunk_frames]f32 }` (with `Ring = Spsc(Chunk, 4096)` ≈ 8.4 MiB — keeps memory flat while supporting stereo).
5. `src/engine/record.zig:34-64`: Update `Take` to `channels: u8`, `samples: [2][]f32` (or `[][]f32`); `Take.commit` passes `t.channels` to `addMedia` and `MediaStore.put`.
6. `src/engine/record.zig:66-244`: Update `Writer` to write `wav.header(.pcm24, ch, ...)`, `wav.encodeFrames(.pcm24, slices[0..ch], ...)`, and `frames * 3 * ch` byte length. (Once Spec 2A lands, long takes >30 s commit directly as `StreamSource` instead of keeping `Writer.samples` in RAM!)
7. **Live Audio Input Monitoring (`src/engine/render.zig:renderTrack`)**: Currently only MIDI tracks implement `Monitor` (`.in` / `.auto` / `.off`). Wire audio tracks to sum `rt.in_bufs[t.input..]` into `bl`/`br` pre-FX when `t.monitor == .in` or (`t.monitor == .auto and t.arm and !r.playing`), respecting `D112` (USB-C direct monitoring default = `.off` so monitoring never doubles the singer's mic!).
8. **Future N-Channel / Surround Bus Path**: Parameterize `render.Renderer.bus` from `[64][2][4096]f32` to a flat pool indexed by `Track.channels: u8 = 2` (up to 8 ch = 7.1) and generalize `DelayBox.ring` to `[][]f32` while keeping a specialized 2-channel hot loop.

---

## Spec 2D: VCAs & Modular Rack Node Graph (`D12`)

### VCAs (Control-Only Gain/Mute/Solo)
- **Model**: Add `.vca` to `TrackRole` (or `Project.vcas`) + `Track.vca: Id = none` (inert default → R32-safe). `src/core/tracks.zig` classifies `.vca` alongside mixer tracks and rejects audio routing (`parent`/sends) into a VCA.
- **Engine (`graph.zig` & `render.zig`)**:
  - Static: multiply VCA `dbToLin(vca.gain_db)` into slave track `fader` and combine VCA `mute`/`solo` into `audible`.
  - Automated: in `render.zig:automatedGain`, sum VCA's `track_gain` automation lane in dB before `dbToLin`.
  - **Bonus bugfix:** Propagate automated track gain *and* VCA gain to post-fader `SendC`s (today `graph.zig:1585` bakes post-fader send gain statically at compile time).

### Rack Node Graph (`D12` — One Data Model, Two Views)
- **Model**: Add `RackEdge { id: Id, track: Id, from_dev: Id, from_port: u8, to_dev: Id, to_port: u8, kind: { audio, sidechain, mod }, gain_db: f32 = 0 }` (plus `Device.node_x/y: f32` view hint). When a track has **zero** `RackEdge`s, it runs the exact linear `Track.devices` chain (100% backward-compatible!).
- **Engine (`graph.zig` & `render.zig`)**:
  - Topological sort of rack nodes at compile time (reject cycles without an explicit delay node ≥ 1 block, per SPEC §6).
  - Insert **per-branch PDC** via `DelayPool` (`edge.id ^ (0xFB << 56)`) before merge points so parallel chains (e.g. parallel compression, multiband splits) remain sample-aligned.
  - Allocate a small pool of internal rack stereo buffers in `Scratch` (`rbuf: [8][2][max_block]f32` = 256 KiB/worker) on the control thread.

---

## Spec 2E: Layer-1 C-ABI Infrastructure Shims (R33 Blueprint)

Exact integration contracts for the AGPL-3-compatible libraries recommended in [R33](R33-sota-oss-specs-and-reuse.md#L168-L179). Every module uses `haveSdk()` + `available: bool` + `unavailable.zig` stub so WASM and offline dev builds never break:

| Module | Library & Licence | Build Pattern | C API Surface | Thread / RT Contract | What It Unlocks |
|---|---|---|---|---|---|
| **`src/midi_io/`** | **`libremidi`** (BSD-2-Clause) | Pattern A (static C++20 lib, `.ReleaseFast`, official `libremidi-c.h`) | `libremidi_midi_in/out_new`, `open_port`, UMP & MIDI 1 callbacks, `send_message` / `send_ump` | Lock-free SPSC ring between MIDI callback thread ↔ audio thread (`engine/midi.zig`) | **External MIDI Output**, **MIDI 2.0 (UMP)**, **MIDI Clock/MTC**, Windows & Linux MIDI parity |
| **`src/platform/miniaudio.zig`** | **`miniaudio`** (`miniaudio.h`, MIT-0 / PD) | Pattern A (single C file, `.ReleaseFast`) | `ma_context_get_devices`, `ma_device_init/start/stop`, WASAPI low-latency shared/exclusive | OS audio callback calls `Engine.processCycle` directly (zero alloc) | Instant **Windows WASAPI** audio I/O + multi-device Linux enumeration (keeps native Zig CoreAudio HAL on macOS!) |
| **`src/dsp/sfizz_shim/`** | **`sfizz`** (BSD-2-Clause) | Pattern A/B (`sfizz.h` official C API) | `sfizz_create_synth`, `sfizz_load_file`, `sfizz_send_note_on/off/cc`, `sfizz_render_block` | `load_file` on control/worker thread; `render_block` RT-safe (preallocated voices; verify with `test-rt`) | Native **SFZ multisample instrument** (pro acoustic pianos, strings, drums, orchestral kits) |
| **`src/dsp/conv_shim/`** | **`zita-convolver`** (GPL-3.0-or-later) | Pattern A (small C++ shim) | `conv_create(sr, block, ir_len)`, `conv_load_ir`, `conv_process` | Zero-latency partitioned FFT on audio thread + worker thread for tail partitions (verify with `test-rt`) | Native **Convolution (IR) Reverb** & amp/cab IR loader |
| **`src/ctrl/`** | **`liblo`** (LGPL-2.1+) + **`libartnet`** (LGPL-2.1) | Pattern A (`@cImport` C headers) | `lo_server_thread_new`, `lo_send`; `artnet_new`, `artnet_send_dmx` | Dedicated network thread → posts `core.Command` / `ParamAddr` updates through control queue (never RT thread) | **OSC control surfaces** (TouchOSC / Open Stage Control) + **DMX512/Art-Net lighting & lasers (`D48`)** |
| **`src/sync/ltc.zig`** | **`libltc`** (LGPL-3.0-or-later) | Pattern A (tiny pure C lib) | `ltc_decoder_create/write_float`, `ltc_encoder_create/encode_frame` | Audio thread writes samples to SPSC ring or encodes pre-allocated frame buffer (verify with `test-rt`) | **SMPTE / LTC** hardware & video timecode sync (pairs with `D47` Blender video) |
| **`src/io/ptx_shim/`** | **`libptformat`** (Ardour, GPL-2.0-or-later) | Pattern A (C++ shim, offline only) | `ptx_open`, tracks/regions/audio-files iterator | Offline `App.Long` import thread only | Pro Tools `.ptx` / `.ptf` session import (`D66`) |

---

## Summary Roadmap for Antigravity & Claude

| Track | Spec | Owner Approval Status | Ready to Build When Owner Says Go? |
|---|---|---|---|
| **R30 / D181** | Spec 1A: `src/io/dawproject.zig` | Decided (`D181`) | **Yes** — zero external deps, pure Zig |
| **R30 / D184** | Spec 1B: Clip FX (`Device.clip`) | Decided (`D184`) | **Yes** — R32-safe single-field schema extension |
| **R30 / D183** | Spec 1C: Loudness UI, Matchering, Auto-EQ, Groove, Audacity MIR/Repair | Decided (`D183`, `D39`) | **Yes** (Zig ports need no download; Audacity source fetch needs Rule 5 OK) |
| **R34 / D182** | [R34](R34-ml-tools.md): `src/ml/` (Basic Pitch, Beat This!, HTDemucs, Qwen3-ForcedAligner) | `D182` decided; bundle cap & dep download pending R34 §7 | Ready after R34 §7 Q1–Q3 answered |
| **R33 / Core** | Specs 2A–2E (Disk streaming, Tempo Map, Stereo Rec, VCAs, Node Graph, Layer-1 Shims) | Pending R33 §7 decisions | Ready after R33 §7 Q1–Q4 answered |
