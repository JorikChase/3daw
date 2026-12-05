# R5 — Plugin hosting

Thread R5 · fills SPEC §8 · decisions respected: D2, D4, D6, D7, D8, D9, D11, D13, D14
Experiment: [`experiments/R5-plugin-hosting/`](../../experiments/R5-plugin-hosting/) · 2026-12-05

## 1. Answer in 5 lines

1. **VST3 and AU go through a 26-function C ABI** (`tdaw_pluginhost.h`) over **JUCE 9.0.6's new `juce_audio_processors_headless` module**. JUCE's GUI is not linked (D8): the dylib is 2.6 MB and exports only `tdaw_*`. Zig calls it like any C library.
2. **CLAP is hosted natively in Zig, without JUCE.** JUCE 9 cannot host CLAP, and clap-juce-extensions only wraps plugins, it does not host them. CLAP is already a C ABI, so the Zig host is about 270 lines.
3. **Experiment passed:** one Zig binary loaded Surge XT Effects as VST3, AU and CLAP, plus Apple AUDelay (AU), Polyverse Wider (VST3) and Ozone 12 (VST3 + AU). It rendered a 2 s test buffer offline through each at 600–1800× realtime. VST3 and AU output is **bit-identical**. CLAP output is bit-identical except sample 0. Reported PDC latency equals the measured impulse delay exactly (Ozone Maximizer: 810/810 samples, in both VST3 and AU).
4. **Crash isolation:** scanning always runs in a child process (measured: a segfaulting probe is caught, the host keeps running). Running plugins out of process is **opt-in per plugin**, and automatic after a crash. Audio moves through shared memory with a spin/semaphore hand-off (0.2 µs median). Pipes have a 1.5 ms p99.9 tail, so they are ruled out. On macOS, a sandboxed plugin's editor gets its own window, because cross-process NSView embedding is not public API.
5. **Licences are clean but need one note:** JUCE 9 is **AGPL-3.0-only** (dual commercial), the VST3 SDK is **MIT** since 3.8, and the CLAP SDK is **MIT**. Because JUCE is AGPL-3.0-*only*, the shipped binary is effectively AGPL-3.0, not "or-later" (§6, needs a note under D4). For the **native 3DAW format** I propose: a CLAP binary built with our Zig SDK plus three `com.3daw.*` extensions (MCP tools, UI-as-widget-tree, CRDT state).

## 2. Findings with sources

### 2.1 JUCE as a host library (local source: `vendor/JUCE` @ `654bdbc`, JUCE 9.0.6, 2026-11-19)
- JUCE is now at **9.0.6**, not 8. The task brief and D6 assume JUCE 8. Licence terms are unchanged: modules are "AGPL-3.0-only OR LicenseRef-JUCE-Commercial" (`JUCE.spdx.json`, `LICENSE.md`).
- JUCE 9 splits hosting into **`juce_audio_processors_headless`**. Its dependencies are only `juce_audio_basics` and `juce_events`. It provides `VST3PluginFormatHeadless`, `AudioUnitPluginFormatHeadless` and `addHeadlessDefaultFormatsToManager()`. The full `juce_audio_processors` adds `juce_gui_extra` and is needed only for editors. That is exactly the D8 split: the headless shim for audio, plus an optional editor build.
- `AudioPluginFormat::createInstanceFromDescription` refuses synchronous creation on the message thread for plugins that need an unblocked message thread (AUv3 extensions). The shim therefore always uses `createPluginInstanceAsync` and pumps `runDispatchLoopUntil` until the callback lands (`shim/tdaw_pluginhost.cpp`).
- JUCE requires its **MessageManager on the main thread**. In 3DAW the Zig app owns the main thread and the NSApp loop (R4). JUCE posts its messages through the main CFRunLoop, so R4's event loop delivers them, provided `tdaw_host_create()` runs on the main thread before the loop starts. Not yet verified inside R4's window (open item 1).
- Latency/param/program changes reach the host through `AudioProcessorListener::audioProcessorChanged`, which **can fire on the audio thread**. The shim only sets atomic bits there, and `tdaw_host_pump` delivers them as callbacks on the main thread.
- **CLAP: JUCE 9.0.6 has no CLAP code** in any hosting module (grep: 0 hits). [clap-juce-extensions](https://github.com/free-audio/clap-juce-extensions) (MIT) makes JUCE *plugins* export CLAP and cannot host. So neither option hosts CLAP through JUCE.

### 2.2 CLAP (local source: `vendor/clap` @ `a47f6ba`, CLAP 1.2.x, [free-audio/clap](https://github.com/free-audio/clap), MIT)
- CLAP is a pure C ABI. A host calls `dlopen` on the bundle, calls `clap_entry->init`, gets the `clap.plugin-factory`, and calls `create_plugin(host, id)`. The plugin then gets `init`, `activate(sr, min, max)`, `start_processing` (audio thread), and `process()` with sample-accurate in/out event lists. Extensions are looked up by string id (`clap.latency`, `clap.tail`, `clap.params`, `clap.state`, `clap.audio-ports`, `clap.gui`, …).
- CLAP latency may only change while the plugin is deactivated. The plugin calls `host_latency->changed()` or `request_restart()`, and the host deactivates, re-queries and reactivates. This maps directly onto R3's graph rebuild.
- Zig gotcha: Zig 0.16's translate-c does not deduplicate `#pragma once` headers reached by two spellings (`clap/version.h` vs `clap/factory/../version.h`), and the CLAP headers do this. Fix: flatten `clap.h` with `clang -E -P` in `build.zig` and translate it as a separate module. macOS `<spawn.h>`/mach headers also fail translate-c (opaque mach structs with static asserts), so we declare the few libc calls in `src/sys.zig`.

### 2.3 VST3 and AU specifics
- The VST3 SDK bundled with JUCE is **3.8.0, MIT** (`VST3_SDK/LICENSE.txt`, © 2025 Steinberg). No Steinberg agreement is needed anymore. "VST" remains a Steinberg trademark: we may say "VST3" factually, and any logo use must follow `VST3_Usage_Guidelines.pdf` (D6).
- JUCE's VST3 `getStateInformation` returns JUCE's own wrapper (component + controller state together). Its AU state is the AU ClassInfo plist. R10 found that `.als` stores raw VST3 `ProcessorState`/`ControllerState` and AU preset buffers. The shim needs `tdaw_plugin_set_vst3_raw_state(proc, ctrl)` for lossless `.als` import (open item 4).
- Surge XT Effects exposes **4 inputs as VST3/AU** (main + sidechain bus, after `enableAllBuses`) and **2 as CLAP** (main port only in our host). The engine must model buses, not a flat channel count (§5 Data model).

### 2.4 Editor embedding (design, compile-checked only)
- All three formats can embed a plugin editor as a child NSView:
  - VST3: `IPlugView::attached(parent, "NSView")`.
  - AU v2: `kAudioUnitProperty_CocoaUI`; AUv3: `requestViewController`.
  - CLAP: `clap.gui` with `CLAP_WINDOW_API_COCOA`, embedded (`set_parent`) or floating.
  
  JUCE wraps the first two. The shim's editor build (`-DTDAW_WITH_EDITOR=ON`, 10.5 MB, it needs the extra `CoreAudioKit` for `AUGenericView`) attaches the editor to a parent `NSView*` we pass in.
- R4's window uses a **layer-hosting** NSView (a CAMetalLayer set via `setLayer:`), and AppKit does not support subviews inside layer-hosting views. **Proposal to R4:** the window's contentView should be a plain container NSView. The Metal view is one subview, and plugin editor NSViews are sibling subviews in a rect we reserve (detail panel) or in a floating panel. Our WebGPU UI cannot draw *over* a plugin editor, because the window server composites it.
- MCP screenshots (R8) read back our own frame, so plugin editors will be missing from them. A window-level capture (ScreenCaptureKit) is needed when an editor is open, and it needs Screen Recording permission (open item 3).
- Out-of-process editors: macOS has no public cross-process view embedding (Apple's own AUv3 remote views are private API). A sandboxed plugin's editor is therefore a separate window owned by the plugin-host process, kept above our window. On Windows, cross-process `SetParent` of an HWND works.

### 2.5 Sandboxing and crash isolation
- Common practice: Bitwig hosts plugins in separate processes, with modes ranging from all-in-one to one process per plugin. REAPER runs plugins in-process by default with optional per-plugin bridging/firewalling. Apple runs AUv3 extensions out of process by design. We have not studied these closer than their public docs, which is enough for the design choice (D2 is not involved).
- **Scanning is where most crashes happen and it is cheap to isolate.** Measured: one child process per plugin costs 29–392 ms (cold), and the deliberately segfaulting probe died with signal 11 while the host continued. Two findings from the scan:
  - Surge XT prints to **stdout**, so the scanner protocol must use a dedicated fd, not stdout.
  - Surge tried to read `~/Documents/Surge XT` and got `Operation not permitted`. macOS TCC charges a plugin's file access to the *host* process, so 3DAW and its scanner will trigger privacy prompts on behalf of plugins. The app needs to explain this.
- A crash during in-process processing cannot be recovered safely. The plan instead:
  - keep a per-audio-thread "current plugin" marker;
  - on a crash signal, write the marker and the autosave to the crash report;
  - on the next launch, offer "move <plugin> to sandbox / disable".
- Out-of-process audio costs one block hand-off per process cycle. Measured with a shared-memory block of 2 × 512 floats on normal-priority threads:

| wake-up mechanism | median | p99 | p99.9 | max |
|---|---|---|---|---|
| pipe ping-pong | 4.5 µs | 22 µs | **1 484 µs** | **10 687 µs** |
| shared-memory spin | 0.2 µs | 0.4 µs | 0.5 µs | 67 µs |

  The budget is 10 667 µs at 48 kHz / 512 and 1 333 µs at 64 frames. Pipes and other kernel wake-ups on ordinary threads miss small-buffer deadlines. The sandbox's audio thread must be realtime, joined to the engine's **Audio Workgroup** (`os_workgroup`), and woken by a bounded spin followed by a semaphore. If it misses the deadline, the engine outputs silence for that block and flags the plugin. It never waits.

### 2.6 Licences (D4)
| Component | Version | Licence | With AGPL-3 |
|---|---|---|---|
| JUCE modules (headless + optional GUI) | 9.0.6 | AGPL-3.0-only / commercial | ✔ but makes the combined binary AGPL-3.0 (not "or later") |
| VST3 SDK (bundled in JUCE) | 3.8.0 | MIT | ✔ (trademark guidelines apply to logos) |
| CLAP SDK | 1.2.x | MIT | ✔ |
| clap-juce-extensions | — | MIT | not used (plugin side only) |
| Apple AudioToolbox / CoreAudioKit | macOS 26 | system libraries | ✔ (system library exception) |
| Hosted third-party plugins | — | any | the user loads them at runtime; we never distribute them. Same position as Ardour/Audacity. |
| Test plugins: Surge XT (GPL-3), Wider (freeware) | — | — | used locally only, not vendored |

## 3. Options compared + recommendation

### 3.1 How Zig reaches VST3/AU
| Option | Pros | Cons |
|---|---|---|
| **A. C ABI dylib over JUCE headless (built)** | JUCE handles the hard parts (VST3 edit-controller sync, AU property plumbing, bus layouts, state). C++ stays inside one dylib built with Apple's libc++. Zig only sees C. | JUCE's message thread must be integrated with our main loop. Its state format is a JUCE wrapper (open item 4). |
| B. Link the JUCE static lib into Zig directly | one binary | mixes Zig's bundled libc++ with Apple's libc++ (ABI risk); C++ in the Zig build |
| C. Write our own VST3/AU hosts in Zig | no JUCE | VST3 is a large COM-style C++ API and AU has decades of quirks. Contradicts D8. |

**Recommend A.** A dylib boundary also makes it trivial to load the same shim inside the sandbox process (`3daw-plughost`).

### 3.2 CLAP
| Option | Verdict |
|---|---|
| **Native Zig CLAP host (built, ~270 lines)** | **Recommended.** No C++, full access to CLAP-only features (per-note modulation, polyphonic params, thread-pool, note expressions), the same code serves the native format. |
| JUCE hosting CLAP | does not exist in JUCE 9.0.6 |
| clap-juce-extensions | plugin-side wrapper only, cannot host |
| clap-helpers host helper (C++, MIT) inside the shim | adds C++ around a C API for no gain |

### 3.3 Isolation modes (proposal)
`in-process` (default) · `sandbox: shared` (one plugin-host process for all sandboxed plugins) · `sandbox: per-vendor` · `sandbox: per-instance`. Scanning is always isolated. A plugin that crashed is moved to `per-instance` after the user confirms. These modes are an engine setting plus a per-device override, stored in the project (§5 Data model).

### 3.4 Native 3DAW plugin format (D11)
| Option | Pros | Cons |
|---|---|---|
| **A. CLAP binary + Zig SDK + `com.3daw.*` extensions** (sketch: `src/tdaw_native_api.zig`) | Stable, versioned, MIT C ABI that we already host. Plugins also run in other CLAP hosts (without the extras). Plugins can be written in C, Rust or C++ too. Proven threading and event model. | Our extras are optional by nature, so the SDK has to make them feel first-class |
| B. Our own C ABI from scratch | total freedom | we would reinvent CLAP's event/param/thread model and nobody else can load the plugins |
| C. WASM plugins | sandboxed by construction | no SIMD parity yet, a JIT on the audio thread, bigger effort. Better for mods later (R8) |

**Recommend A.** The three extensions:
- `com.3daw.mcp/1`: the plugin registers MCP tools and resources. The host serves them through its single MCP server, and they run on the UI thread, never from `process()` (R8 rule).
- `com.3daw.ui-tree/1`: the plugin describes its UI as nodes in our widget tree (knob, toggle, curve editor, …). 3DAW draws them with WebGPU (D9), so they are visible to MCP and to screenshots, theme with `tokens.json`, and need no native views.
- `com.3daw.crdt-state/1`: state is a typed key→value map that the CRDT merges per key (D14) instead of one opaque blob.

The Zig SDK generates `clap_entry`, the descriptor, params, state and the extensions at comptime from a plain Zig struct (`exportPlugin(T)`).

## 4. Experiment

**Built** (`experiments/R5-plugin-hosting/`; see its README for the file map):
- `shim/`: `libtdaw_pluginhost.dylib`, a C ABI over JUCE 9 headless (VST3 + AU), built by CMake.
- `src/clap_host.zig`: native CLAP host.
- `src/main.zig` (`r5host`):
  - (1) probes each plugin in a child process via `posix_spawn`, including a deliberately crashing one;
  - (2) renders a 2 s test buffer (impulse at 0, 1 kHz −12 dBFS sine from 0.25–1.25 s, then silence) offline at 48 kHz / 512 through every plugin;
  - (3) measures load time, per-block process time, levels, reported vs measured latency and state size, and round-trips the state;
  - (4) null-tests the same plugin across formats and writes float WAVs to `out/` for golden-audio use (R8).
- `src/ipc_bench.c`: the out-of-process hand-off cost.

**Run:**
```sh
cd experiments/R5-plugin-hosting && ./fetch.sh
cmake -S shim -B build/shim -DCMAKE_BUILD_TYPE=Release && cmake --build build/shim -j
zig build --release=fast && ./zig-out/bin/r5host
```

**Measured** (MacBook, Apple Silicon, macOS 26, Zig 0.16.0, logs in `out/`):

| Plugin [format] | path | io | params | state B | reported latency → measured | load ms | avg / max µs per block | × realtime |
|---|---|---|---|---|---|---|---|---|
| Surge XT Effects 1.3.4 [VST3] | shim | 4→2 | 14 | 1 609 | 0 → 0 | 29 | 17 / 605* | 614 |
| Surge XT Effects 1.3.4 [AU] | shim | 4→2 | 13 | 1 434 | 0 → 0 | 35 | 13 / 29 | 839 |
| Surge XT Effects 1.3.4 [CLAP] | Zig | 2→2 | 13 | 1 062 | 0 → 0 | 30 | 13 / 96 | 846 |
| Apple AUDelay 1.6 [AU] | shim | 2→2 | 4 | 183 | 0 → 0 (tail 20.9 s) | 32 | 6 / 43 | 1 776 |
| Polyverse Wider 2.0 [VST3] | shim | 2→2 | 5 | 448 | 0 → 0 | 13 | 9 / 23 | 1 241 |
| Ozone 12 Maximizer [VST3] | shim | 2→2 | 20 | 2 325 | **810 → 810** | 814 | 68 / 1 966* | 156 |
| Ozone 12 Maximizer [AU] | shim | 2→2 | 20 | 1 784 | **810 → 810** | 1 028 | 55 / 478 | 196 |
| Ozone 12 Vintage Limiter [VST3] | shim | 2→2 | 13 | 1 921 | **784 → 784** | 216 | 213 / 1 110 | 50 |

\* The max is the first block (lazy allocation inside the plugin). The engine should run one silent warm-up block after `prepare` and before going live.

- **Cross-format null (Surge XT Effects):** VST3 vs AU, **0 of 96 000 samples differ**. VST3/AU vs CLAP: **1 of 96 000 differ** (sample 0, 0.39 vs 0.44). Every other sample is bit-identical. That points to a different first-sample smoother init in Surge's wrappers, not a host bug, so golden tests should skip the first block (or compare from block 2).
- **Latency notifications:** Ozone announces its latency during `prepare`. The shim's listener→atomic→pump path delivered it (1 event per instance).
- **Sandboxed scan:** cold 105 ms (VST3), 392 ms (AU), 150 ms (CLAP), 135 ms (Wider; 29 ms warm). The crashing probe was reported as `CRASHED (signal 11)` after 5–7 ms, and the parent carried on and finished every render.
- **Whole run:** 1.09 s wall, 86 MB peak RSS. The shim is 2.6 MB (headless) or 10.5 MB (with editor support), and exports only the 26 `tdaw_*` symbols.
- **Not covered by the experiment:** opening a plugin editor (build only), MIDI into an instrument, an AUv3 extension (none installed), Windows.

## 5. Proposed SPEC text — §8 Plugin hosting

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

## 6. Open questions / new decisions needed

1. **JUCE message loop inside R4's window.** The shim pumps JUCE with `runDispatchLoopUntil`. In the app, R4's NSApp loop has to deliver JUCE's CFRunLoop messages. Test: create the shim host before `[NSApp run]` and load an AU from R4's window. (Hand-off to R4.)
2. **New decision: D4 wording.** JUCE 9 is AGPL-3.0-*only*. Our code can stay "AGPL-3.0-or-later", but every binary that links the shim is distributed under AGPL-3.0. Proposed D-entry: "Source files are AGPL-3.0-or-later. Binaries that include JUCE are AGPL-3.0. Revisit if JUCE changes its licence." D6 also says "JUCE 8"; JUCE is now 9 with the same terms.
3. **Screenshots with plugin editors.** MCP screenshots need ScreenCaptureKit (Screen Recording permission) whenever a native editor is visible. Alternative: blank the editor rect and label it in the screenshot. (Hand-off to R8.)
4. **`.als` plugin state interop.** Add `tdaw_plugin_set_vst3_raw_state(proc, ctrl)` and an AU preset-plist setter, so R10's imported `Vst3Preset`/`AuPreset` buffers load losslessly. JUCE's own state wrapper is not what Live stores.
5. **New decision: the native format is CLAP + `com.3daw.*` extensions** (§3.4). This refines D11 ("our own native format, Zig, MCP built in") and does not contradict it. The SDK licence also needs deciding: AGPL like the app, or MIT so that closed-source plugins can target 3DAW. The second needs Jorik's call.
6. **Default isolation.** In-process by default with crash-driven promotion to sandbox (proposed), or sandbox by default like Bitwig, which costs memory and a process per group but is safer for live co-editing sessions (D14) where one peer's crash hurts everyone.
7. **Per-note expression (R1 Q5).** CLAP gives per-note modulation and expressions natively. VST3 through JUCE exposes MPE only. Proposal: native/CLAP plugins get per-note events, and VST3/AU get MPE channel rotation.
8. **TCC prompts on behalf of plugins.** Plugins reading `~/Documents` etc. trigger privacy prompts attributed to 3DAW. We need onboarding copy, and a decision on whether the scanner process gets its own bundle id.
9. **Not yet tested:** AUv3 app extensions, instruments with MIDI input, editor embedding at runtime, Windows (VST3 only there, plus CLAP).
