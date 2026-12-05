# R4 — UI stack: Zig window + WebGPU

Thread R4 · fills SPEC §4 · decisions D9, D13, D10, D23, A1, A3 · 2026-12-05 · status: **experiment done on macOS (M3 Pro, 120 Hz ProMotion); Windows not built yet**

## 1. Answer in 5 lines

1. Zig 0.16 opens and owns the native window without Swift/ObjC sources: `objc_msgSend` from Zig, a layer-hosting `NSView` with a `CAMetalLayer`, transparency via `opaque=NO` + premultiplied alpha. WebGPU renders straight into that layer.
2. **One renderer source builds against both Dawn and wgpu-native.** Both now implement the standard `webgpu.h`, so `@cImport` is enough (no binding library). Only 2 lines differ, for event polling.
3. A 200-track, 8,486-clip timeline (≈9–13k instanced quads: clips, waveforms, Inter text, grid) at 2880×1800 holds **120.0 fps at 120 Hz and 60.0 fps at 60 Hz on both backends**, with 0–1 missed frames out of about 1,200 per 10 s run. CPU per frame is 0.46–0.73 ms p50. GPU per frame is 0.54–0.76 ms (**7–9 % of the 8.33 ms budget**).
4. **Recommendation: Dawn**, with the code kept on the standard `webgpu.h` so wgpu-native stays a tested drop-in fallback. GPU cost is a tie. Dawn wins on what matters next: premultiplied-alpha transparency on Metal, mailbox present and higher uncapped throughput (406 vs 181 fps), daily prebuilt SDKs for macOS/Windows/Linux, and native interop (SharedTextureMemory for D3D12/DXGI/IOSurface) that Windows transparency and plugin compositing will need. Its shader compiler (Tint) also handled a WGSL field that wgpu's compiler (naga) miscompiled.
5. Widget model: a **retained tree with stable ids**, with draw lists emitted every frame from it ("retained state, immediate output"). It costs 0.1–0.25 ms per frame. Hit-testing and the MCP tree read the same nodes, so a test sees exactly what is drawn (45/45 visible clips hit-test to their own node). Text uses HarfBuzz + FreeType (FTL) in production; stb_truetype is only for the prototype.

## 2. Findings with sources

**WebGPU implementations** (checked 2026-12-05)
- **Dawn** ([google/dawn](https://github.com/google/dawn)): Chrome's WebGPU implementation in C++, BSD-3-Clause. GitHub now publishes **daily prebuilt release tarballs** for macOS (arm64 + intel), Windows, Linux and Android, plus a headers package and an Apple xcframework. We used `v20261204.172925` (`Dawn-…-macos-latest-Release.tar.gz`, 11.8 MB). It contains one static `libwebgpu_dawn.a` (21.6 MB) and Tint libs. Linking needs `libc++` and the Metal/QuartzCore/IOKit/IOSurface frameworks. The bundled third-party code includes Abseil and SPIR-V tooling (both Apache-2.0, visible in `nm`).
- **wgpu-native** ([gfx-rs/wgpu-native](https://github.com/gfx-rs/wgpu-native)): the C API over Rust `wgpu-core`/`naga`, MIT OR Apache-2.0. The prebuilt release `v29.0.1.1` (2026-06-23) is the latest. The repo is active (pushed 2026-12-04), but releases trail by months. It ships a static lib (34 MB) and a dylib (6.9 MB), with standard `webgpu.h` plus `wgpu.h` extensions (`wgpuDevicePoll`, an `Occluded` acquire status, GLSL/SPIR-V input). The bundled crates include naga 29.0.3, wgpu-core/hal 29.0.3, objc2 0.6, petgraph and others, all MIT/Apache (from `strings` on the archive).
- **Header parity:** both headers come from [webgpu-native/webgpu-headers](https://github.com/webgpu-native/webgpu-headers). Every struct we touch (`WGPUSurfaceConfiguration`, `WGPUTexelCopy*`, `WGPUStringView`, callback-info structs, `WGPUSurfaceSourceMetalLayer`) is identical. Dawn's header has 5,150 lines because of its extensions. The renderer compiled against Dawn **first try** after being written against wgpu-native.
- **Zig bindings:** community bindings exist, e.g. [zig-gamedev/zgpu](https://github.com/zig-gamedev/zgpu) (Dawn-based, MIT, active) and [bronter/wgpu_native_zig](https://github.com/bronter/wgpu_native_zig) (last push 2025-08). Now that the C header is stable, **we do not need them**: `@cImport("webgpu/webgpu.h")` plus `std.mem.zeroes` for descriptors worked unchanged in Zig 0.16.0, and keeps us off a third-party pin.
- **Surface capabilities on Metal, measured:**

  | | present modes | composite alpha modes | CopySrc on surface |
  |---|---|---|---|
  | Dawn | fifo, immediate, **mailbox** | opaque, **premultiplied** | yes |
  | wgpu-native v29 | fifo, immediate | opaque, **unpremultiplied** | yes |

  So true premultiplied transparency works only on Dawn. wgpu needs an extra un-premultiply pass (our fallback skips it, so translucent areas render slightly darker).
- **naga bug found:** a WGSL struct member named `half` was emitted unescaped into MSL (`metal::float2 half [[user(loc1)]]`) and pipeline creation failed. Tint compiled the same shader fine. The workaround is to rename the field. Worth an upstream issue.
- **Windows surface sources (from the headers, not run):** both have `WGPUSurfaceSourceWindowsHWND`. Only Dawn adds composition-based sources (`…WinUISwapChainPanel`, `…UWPSwapChainPanel`, `…WindowsCoreWindow`) and `SharedTextureMemory` for `D3D12Resource`, `DXGISharedHandle`, `D3D11Texture2D`, `D3DSwapchain` and `IOSurface` (160 references in its header, none in wgpu-native's). Per-pixel-transparent windows on Windows need a DirectComposition swap chain. An HWND swap chain cannot do it ([MS: DirectComposition](https://learn.microsoft.com/en-us/windows/win32/directcomp/directcomposition-portal)). Dawn gives us a path to it, wgpu-native's C API does not.

**Window, pacing and visibility on macOS (measured)**
- `NSWindow` style `fullSizeContentView` + `titlebarAppearsTransparent` gives an Ableton-like custom chrome. Only the traffic lights are AppKit's. Transparent: `setOpaque:NO`, `backgroundColor = clearColor`, `CAMetalLayer.opaque = NO`, surface `alphaMode = Premultiplied`. The framebuffer readback shows alpha 232 in translucent wells and 255 on opaque panels.
- **Occlusion matters for benchmarks:** a CLI-spawned app's window was never on-screen while the Claude app was full-screen. `occlusionState` had no Visible bit, and `CGWindowListCopyWindowInfo` did not list it. In that state **Dawn kept "rendering" at 120 fps into an invisible layer, while wgpu-native returned `Occluded` (0x30001) and skipped the frame**, which is the better behaviour. Launching as a `.app` through LaunchServices did not help, because macOS 14+ cooperative activation keeps a background-launched app off the full-screen Space. A **non-activating `NSPanel`** (style bit 7) at status level with `canJoinAllSpaces | fullScreenAuxiliary` does show up, and all numbers below come from that visible panel. The production app is a normal foreground app, so this applies only to test harnesses: R8's headless CI runner must render offscreen or run with a visible session.
- **Frame pacing:** `CADisplayLink` from `-[NSView displayLinkWithTarget:selector:]` (macOS 14+) was created, unpaused, and never called back. We tried view and screen links, with and without `preferredFrameRateRange`, CLI and `.app`, visible and hidden. `CVDisplayLink` delivered 120 callbacks/s at once. The experiment paces with CVDisplayLink → `dispatch_semaphore` → main thread, with divider 1 (120 Hz) or 2 (60 Hz) on the ProMotion panel. Apple deprecated CVDisplayLink in macOS 15 in favour of CADisplayLink, so this is an **open item** (§6).
- `immediate` present is not tearing-free-uncapped on macOS windowed. It still goes through the compositor, but Dawn reached 406 fps (acquire 1.1 ms) where wgpu-native reached 181 fps (acquire 6.9 ms, it blocks on drawables).
- Cold start: first-ever `Gpu.init` took 0.67 s (wgpu) and 1.48 s (Dawn), mostly Metal shader/pipeline caches. Warm starts took 5–15 ms.

**Text**
- The experiment uses stb_truetype ([nothings/stb](https://github.com/nothings/stb), MIT/public domain). It packs Inter Regular/Medium ([rsms/inter](https://github.com/rsms/inter) 4.1, OFL-1.1) into one 1024×512 R8 atlas at 3 sizes × backing scale (22/20/18 px for 11/10/9 pt tokens). That gives crisp grayscale text at 2× and costs about 1 instance per glyph. It cannot shape (no GPOS kerning or ligatures), has no hinting, no fallback, no bidi and no colour emoji.
- Production candidates, all AGPL-3 compatible:
  - **HarfBuzz** (Old-MIT) for shaping, the standard in Chrome, Android and Godot.
  - **FreeType** under its **FTL** option (BSD-style with a credit clause, GPLv3-compatible per FSF) for rasterising and hinting.
  - **kb_text_shape** ([JimmyLefevre/kb](https://github.com/JimmyLefevre/kb), zlib) as a single-header shaper/segmenter alternative.
  - **SheenBidi** (Apache-2.0) for bidi.
  - **msdfgen** (MIT) if we ever want resolution-independent zoomed text.

  Font *discovery and fallback* should use CoreText on macOS and DirectWrite on Windows. Rasterising stays ours, so text looks identical on both and in screenshots.
- Fonts from tokens: Inter + JetBrains Mono (both OFL-1.1) ship as files beside the binary. OFL permits bundling with GPL software. The fonts stay OFL.

**Widget tree: retained vs immediate**
- Immediate-mode GUIs (Dear ImGui, microui) rebuild UI from code every frame. That is easy to write, but ids are hashes of labels or call sites. They have no persistent identity for accessibility or automation, and animations or transitions need side tables. Retained trees (Qt, AppKit, browsers) give stable nodes but add invalidation and layout complexity.
- D13 needs stable ids, roles, bounds, states and input injection. R8's contract asks for "a stable dotted `id` (from model ids, not labels), `role`, `bounds`; a node table the UI thread can snapshot each frame; async readback of the last presented frame". R9's motion tokens need animatable properties on persistent nodes. **All of these favour retained.** The experiment keeps a flat retained node table: 9,691 nodes (id, parent, role, space, rect, name, states). It is built once in 0.16 ms and only changes with the project. Each frame it is culled by binary search (tracks sorted by y, clips by x) and emitted as GPU instances in 0.08–0.25 ms. That is "retained state, immediate output": no per-widget GPU objects, no dirty-rect bookkeeping, one draw call.
- MCP view: the full table is 1.8 MB / 4.7 ms as JSON. Visible-only is **27 KB / 0.06–0.15 ms** (141 nodes). That confirms R8's note that `get_ui_tree` needs visible-only, `root` and `depth` filters. Dotted ids are generated from model ordinals (`arrangement.track.184.clip.12`, `…header.mute`). A self-check hit-tests the centre of every visible clip and gets back its own node: **45/45**.
- R5 constraint: plugin editors are native `NSView`s and cannot live inside a layer-hosting Metal view. The window's `contentView` must be a plain container, with the Metal view and editor views as sibling subviews. That fits this design: our view is a sibling, not the content view.

## 3. Options compared + recommendation

| Question | Options | Recommendation |
|---|---|---|
| WebGPU implementation | **Dawn** · wgpu-native | **Dawn.** GPU cost is a tie: 0.54 vs 0.60 ms/frame, and 0.67 vs 0.76 zoomed out. Dawn has premultiplied alpha and mailbox on Metal. It ships daily prebuilt SDKs on all A1 platforms, so we need no C++/GN build and no Rust toolchain. It has SharedTextureMemory and composition surfaces (Windows transparency, plugin/IOSurface compositing, zero-copy screenshots), and it is Chrome's conformance-tested path (Tint compiled what naga did not). Costs: C++ runtime (`libc++`), a binary +1.7 MB larger (9.0 vs 7.3 MB), no semver (pin a dated tag and update deliberately), and it keeps rendering when occluded, so we must check `occlusionState` ourselves (one line). |
| Bindings | zgpu / wgpu_native_zig · **`@cImport` of standard `webgpu.h`** | **`@cImport`** plus a thin Zig helper layer (descriptor builders, `StringView`). No third-party pin, and both backends stay buildable. CI builds both, so wgpu-native remains a fallback. |
| Window layer | GLFW/SDL3 · **own Cocoa/Win32 code in Zig** | **Own code** (D9: Zig owns the window). The ObjC bridge is about 220 lines. Win32 (`CreateWindowExW`, DirectComposition) is similar in size. We need AppKit specifics anyway: NSPanel tricks, plugin-editor sibling views (R5), titlebar chrome, IME, drag-and-drop. |
| Frame pacing (macOS) | CADisplayLink · CVDisplayLink · present-blocking spin | **CVDisplayLink for now** (works, measured), CADisplayLink once we find why it does not fire (§6). Render on demand: when nothing animates and the playhead is stopped, skip frames to save power. |
| Widget model | immediate · retained · **retained tree + per-frame emission** | **Retained tree + per-frame emission**, as measured above. |
| Text | stb_truetype · **HarfBuzz + FreeType(FTL)** · kb_text_shape + stb · OS text APIs only | **HarfBuzz + FreeType** with an LRU glyph atlas per (face, px, scale). OS APIs only for font discovery and fallback. stb_truetype stays in the prototype. |
| Draw primitives | per-widget meshes · vector path renderer (vello-style compute) · **instanced SDF quads + glyph atlas** | **Instanced quads** (rounded rect SDF, glyph, later line/curve segments for automation and envelopes). One pipeline, per-instance clip rect, 64-byte instances. Vector/compute paths only if piano-roll or envelope curves need them. |

## 4. Experiment

**Built:** `experiments/R4-ui-webgpu/` (see its README). Zig 0.16.0, about 2,000 lines. It is a Cocoa window/panel from Zig and a WebGPU renderer against standard `webgpu.h`, built with `-Dbackend=wgpu|dawn`. It draws 200 tracks (every 9th tall), 8,486 clips with names and procedural waveforms, Inter text, a bar/beat grid, a ruler, track headers with M/S/R buttons, the playhead and a scrollbar. Colours and sizes come live from `design/tokens.json` (it parsed v0.1 and v0.2 unchanged). Interactive mode scrolls with the trackpad, and clicking selects clips via hit-test. Bench mode auto-scrolls the whole track list top↔bottom every 6 s while scrolling horizontally at 600 pt/s.

**Run:** `./fetch-deps.sh && ./bench.sh` (results land in `results/*.json`), or `zig build -Dbackend=dawn --release=fast run -- --hz 120`.

**Environment:** MacBook Pro M3 Pro, built-in Liquid Retina XDR (ProMotion, max 120 Hz), macOS 26.6.2, window 1440×900 pt = **2880×1800 px**, ReleaseFast, FIFO present unless noted, 10 s per run, samples start once the window is visible. "Missed" means the interval exceeded 1.5× budget. CPU = cull/emit + encode + submit + present calls (excluding the acquire wait).

| Run | Backend | fps | missed / frames | interval p50 / p99 / max (ms) | CPU per frame p50 / p99 (ms) | UI cull+emit p50 (ms) | instances mean / max |
|---|---|---|---|---|---|---|---|
| 120 Hz | wgpu | 120.1 | 1 / 1193 | 8.33 / 9.32 / 13.2 | 0.66 / 1.69 | 0.22 | 8781 / 9982 |
| 120 Hz | dawn | 120.0 | 0 / 1290 | 8.33 / 8.79 / 10.5 | 0.46 / 1.02 | 0.22 | 8762 / 9981 |
| 60 Hz | wgpu | 60.0 | 1 / 618 | 16.67 / 17.63 / 30.6 | 0.43 / 1.69 | 0.10 | 8768 / 9981 |
| 60 Hz | dawn | 60.0 | 0 / 632 | 16.67 / 17.57 / 18.3 | 0.47 / 1.21 | 0.22 | 8761 / 9974 |
| 120 Hz, zoomed out (4 pt/beat) | wgpu | 120.0 | 0 / 1284 | 8.32 / 9.32 / 9.8 | 0.73 / 1.41 | 0.24 | 10509 / 11391 |
| 120 Hz, zoomed out (4 pt/beat) | dawn | 120.1 | 0 / 1291 | 8.33 / 8.82 / 9.5 | 0.48 / 1.07 | 0.24 | 10505 / 11390 |
| 120 Hz, transparent | wgpu ¹ | 118.7 | 9 / 1188 | 8.33 / 10.39 / 62.3 | 0.57 / 1.67 | 0.18 | 8783 / 9982 |
| 120 Hz, transparent | dawn | 119.3 | 8 / 1286 | 8.33 / 9.62 / 38.0 | 0.24 / 1.08 | 0.10 | 8765 / 9982 |
| spin + immediate (uncapped) | wgpu | 180.6 | 8 / 1943 | 7.86 / 9.83 / 68.2 | 0.75 / 1.47 | 0.23 | 8795 / 9990 |
| spin + immediate (uncapped) | dawn | 406.5 | 12 / 4381 | 1.65 / 9.34 / 98.4 | 0.36 / 0.95 | 0.21 | 8760 / 9990 |

| Offscreen GPU (2880×1800, no compositor) | Backend | instances | GPU ms/frame | % of 8.33 ms | encode+submit CPU ms |
|---|---|---|---|---|---|
| default zoom | wgpu | 9112 | 0.596 | 7.2 % | 0.227 |
| default zoom | dawn | 9112 | 0.538 | 6.5 % | 0.504 |
| zoomed out (1 pt/beat) | wgpu | 13056 | 0.755 | 9.1 % | 0.141 |
| zoomed out (1 pt/beat) | dawn | 13056 | 0.670 | 8.0 % | 0.629 |

¹ wgpu uses `unpremultiplied` alpha (all it offers). Two other 10 s wgpu transparent runs had the panel reported occluded for about 6 s (728 and 754 skipped acquires on the live desktop), leaving 461 and 450 samples at 114–116 fps. Missed frames in the transparent and uncapped rows cluster in the first visible second, when the panel appears.

**Reading:** the timeline is far inside budget. Worst-case p99 CPU is 1.7 ms and GPU 0.76 ms, which leaves more than 75 % of the 8.33 ms frame for the rest of the UI (mixer, devices, piano roll, meters, R9's morphs). The remaining cost is per-instance (≈55 ns GPU per 1k instances zoomed out), so a full Live-style layout should stay below 3 ms. Measuring R9's morph timings in this window is the next experiment.

**Screenshots:** `results/preview-dawn.jpg`, `results/preview-wgpu.jpg`, `results/preview-wgpu-transparent.jpg`. These are downscaled from 2880×1800 framebuffer readbacks (texture → buffer → map, PNG encode 70–95 ms on the main thread, which must move to a worker for MCP). Dawn and wgpu output look identical. UI tree samples: `results/ui-tree.visible.json` (full: `--dump-tree`).

## 5. Proposed SPEC text — §4 UI framework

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

## 6. Open questions / new decisions needed

1. **Decision needed: Dawn as the WebGPU implementation** (D9 says "research picks"). Proposed as a new decision: *"D30: WebGPU via Dawn (pinned prebuilt release); code stays on standard webgpu.h and CI also builds wgpu-native."*
2. **CADisplayLink never fired** from our ObjC-runtime code: view and screen variants, CLI and `.app`, visible and hidden. CVDisplayLink works but is deprecated since macOS 15. Next step: a 20-line Swift/ObjC repro to see whether the problem is our `objc_msgSend` usage, a run-loop mode, or bundling/activation. Not blocking M1.
3. **Windows transparency is unproven.** Both backends have HWND surfaces, and only Dawn offers composition/SharedTextureMemory paths. A Windows experiment should create a DirectComposition swap chain (or a WinUI SwapChainPanel source) with premultiplied alpha and measure. If that fails, we drop per-pixel transparency on Windows. That would need a decision, since D9 lists transparency.
4. **Test harness visibility:** on macOS a hidden window gives meaningless frame times (Dawn) or none (wgpu). R8's CI runner needs a logged-in GUI session with the window visible (NSPanel trick, or a dedicated runner), or should benchmark offscreen (`--gpu-bench`) and treat on-screen pacing as a nightly job.
5. **Upstream reports to file** (outward-facing, needs Jorik's OK): naga MSL `half` identifier escaping. Possibly wgpu-native's missing `Premultiplied` alpha on Metal.
6. **Licence bookkeeping:** neither prebuilt SDK ships its third-party NOTICE files (Dawn: Abseil, SPIR-V tools, …; wgpu-native: about 35 crates). Generate the attribution file at build time before any binary is distributed.
7. **Not yet measured:** R9's motion budget (micro 70 … morph 240 ms + stagger) in this window under the 200-track load; IME/text input; multi-window (detached mixer); high-DPI changes when moving between displays (the code reconfigures on size change only).

## 7. D49 view modes (follow-up experiment, 2026-12-05)

Implements D49 on top of D28 and `design/tokens.json` v0.3.1 `waveform` presets, in the same 200-track / 8,486-clip timeline (Dawn per D40). Run it with `experiments/R4-ui-webgpu/run.sh`; the full matrix is `bench-modes.sh`.

**Answer.** All four modes and mixed overrides hold **120.0 fps at 120 Hz** at 2880×1800. CPU per frame is 0.20–0.30 ms p50 and ≤ 0.56 ms p99. GPU per frame is 0.80–0.91 ms, or ≤ 1.02 ms zoomed out (≤ 12 % of 8.33 ms). Analysis runs at load: 288 s of audio in **161–199 ms** on 11 threads (≈ 0.6 ms per audio second, about 1,700× realtime). Spectral data on the GPU is **7.42 MiB** for that audio.

### How it works
- **Audio.** Clips reference audio *assets* with a start offset, as clips do in a DAW. Without `--audio`, 36 assets are synthesised in Zig: 12 track types × 3 variants, 8 s loops at 48 kHz.
  - kick: pitched sine sweep 150+→45 Hz
  - snare: band-passed noise + 185 Hz body
  - hats: high-passed noise, closed and open
  - bass: low saw through a swept low-pass
  - pad: Am–F–C–G detuned saws
  - lead: 16th arpeggio
  - vox: glottal saw through three formant band-passes, with vowels changing per syllable
  - FX: noise riser/downlifter with a swept band-pass
  - perc, keys (EP partials), strings, bus (sub-mix)

  `--audio DIR` loads WAVs instead (16/24/32-bit int or float, any rate or channel count, mixed to mono). This was tested with a log sweep, noise and a gated tone; the sweep draws as the expected curve on the log axis.
- **Analysis** (`src/audio.zig`): a 256-sample hop with a 2048-point Hann FFT centred on each slice; assets loop, so the window wraps. Per slice it stores:
  - peak and RMS;
  - spectral centroid, magnitude-weighted over 30 Hz–16 kHz and stored as a position on the log-Hz axis;
  - low/mid/high band amplitudes (< 250 Hz, 250 Hz–4 kHz, > 4 kHz), defined as peak × √(band energy share) so the three partition the peak;
  - a **64-bin log-frequency column**, 30 Hz–16 kHz, −80..0 dBFS → u8.

  The work is spread over all cores, one job per asset (`std.Thread`).
- **Multi-resolution:** level *k* merges 2ᵏ level-0 slices. It keeps the max peak and band maxima, takes the power mean of RMS, weights the centroid by energy, and averages the spectrum. Each frame the CPU picks, per clip, the level with about one slice per physical pixel, so cost does not depend on zoom.
- **GPU layout:** two read-only storage buffers. The summary buffer holds 2 × u32 per slice (peak|rms|centroid, low|mid|high): 0.82 MiB. The spectrum buffer holds 16 × u32 per slice: 6.60 MiB. A 256×4 RGBA8 ramp texture holds the `spectrum`, `heat` and `ice` presets resampled on the log-Hz axis. Together that is 7,785,280 bytes for 288 s of audio and 108,072 slices including the pyramid, about **93 MiB per hour of audio**. The spectrogram is 89 % of it (§ Open).
- **Drawing:** every audio clip body is now **one instance**. Its shader works out the slice for each pixel column and draws the mode per pixel:
  - **Clip colour:** peak envelope plus a brighter RMS core, in the clip colour.
  - **Rainbow (default):** the same shape, coloured per slice by its centroid through the active ramp (`--ramp`, default `spectrum`).
  - **3-band:** low, mid and high layers stacked back to front, coloured by the active ramp at 100 Hz, 1 kHz and 8 kHz.
  - **Spectrogram:** a log-frequency heat map with low frequencies at the bottom, using the `heat` ramp (`--spectro-ramp`), alpha from magnitude, on `waveform.body`.

  Instances per frame fell from ~8,800 to **~920**, because waveform columns are no longer separate quads.
- **Global + overrides:**
  - **V** cycles the global mode, which is shown in the top bar ("View: Rainbow (V)").
  - Click a clip, then **Shift+V**, to cycle that clip's override (none → each mode → none).
  - Click a track header, then **Alt+V**, to cycle the track override.
  - Precedence is clip, then track, then global.
  - Clip headers show a one-letter badge (C/R/3/S): accent for the clip's own override, dim for one inherited from its track. Track headers show a mode chip.
  - Keys match on the physical key code, so they work with any keyboard layout. Everyday UI is instant, per D36.
- **MCP / UI tree:** `window` and `arrangement` nodes carry `states.view_mode` (global). Each clip carries `view_mode` (effective), `view_override` (`null` or a mode id) and `asset`. Tracks and headers carry `view_override`, and headers `selected_track`. Example from `results/ui-tree.visible.json`:
  `{"id":"arrangement.track.46.clip.5","role":"clip",…,"states":{"visible":true,"selected":true,"view_mode":"rainbow","view_override":"rainbow","asset":"Strings 1"}}`.
- **Self-test:** `--selftest-keys` drives a clip click, Shift+V ×2, a header click, Alt+V ×3 and V through the same input queue that Cocoa fills, then checks the selection, both overrides, the global mode and the precedence. Result: **6/6 PASS**.

### Results (Dawn, M3 Pro, 2880×1800, 10 s auto-scroll per run)

| Mode | fps | missed / frames | interval p50 / p99 / max (ms) | CPU p50 / p99 (ms) | instances mean / max |
|---|---|---|---|---|---|
| Clip colour | 120.0 | 0 / 1292 | 8.33 / 9.32 / 9.4 | 0.27 / 0.47 | 920 / 1090 |
| Rainbow | 118.9 | 6 / 1279 ¹ | 8.32 / 9.51 / 52.1 | 0.26 / 0.51 | 917 / 1087 |
| 3-band | 119.8 | 4 / 1289 | 8.33 / 9.31 / 23.4 | 0.20 / 0.43 | 916 / 1082 |
| Spectrogram | 120.0 | 0 / 1291 | 8.33 / 9.32 / 10.3 | 0.24 / 0.52 | 920 / 1087 |
| Mixed overrides (`--mixed`) | 120.0 | 1 / 1292 | 8.33 / 9.29 / 14.9 | 0.27 / 0.54 | 1056 / 1245 |
| Spectrogram, zoomed out (4 pt/beat) | 120.0 | 0 / 1289 | 8.33 / 8.81 / 9.1 | 0.30 / 0.56 | 2821 / 3129 |
| Rainbow @ 60 Hz | 60.0 | 0 / 632 | 16.67 / 17.61 / 19.2 | 0.25 / 0.51 | 918 / 1051 |
| Spectrogram, wgpu-native fallback | 120.0 | 0 / 1286 | 8.33 / 8.83 / 9.1 | 0.46 / 0.89 | 921 / 1091 |

¹ That run had 7 frames where the live desktop reported the window occluded (see §2), and the missed frames coincide with them. Every other mode run had 0 occluded frames after start-up.

| Offscreen GPU, ms/frame | Clip colour | Rainbow | 3-band | Spectrogram |
|---|---|---|---|---|
| default zoom (951 instances) | 0.805 | 0.910 | 0.865 | 0.803 |
| zoomed out, 1 pt/beat (6,976 instances) | 0.951 | 1.020 | 1.022 | 0.951 |

Compared with the plain waveform renderer (0.54 ms), per-pixel clip shading costs about +0.3 ms of GPU time and saves about 0.2 ms of CPU. wgpu-native measured 0.78 ms for Rainbow.

**Screenshots** (fixed scroll, bars 21–36, tracks 46–61): `results/modes-clip.png`, `modes-rainbow.png`, `modes-3band.png`, `modes-spectrogram.png`, `modes-mixed.png` (2880×1800, gitignored), with committed JPEG previews `results/preview-modes-*.jpg`. Mixed shows global Rainbow, every 4th track as Spectrogram, every 4th+2 track as 3-band, and every 5th clip elsewhere as Clip colour.

### Observations
- Rainbow reads well on this material. Kicks go red→orange (pitch sweep), snares and hats cyan→violet, bass yellow, vox green with formant shifts, and FX risers sweep through the whole ramp.
- **3-band is dominated by mids** on most synth material. Energy-share bands are honest, but harmonically rich saws put most energy in 250 Hz–4 kHz. Live-like DJ readability may want per-band gain or loudness weighting; that is a design call for R9.
- The spectrogram is clearly the most informative mode at tall track heights. At 48 pt tracks it has about 34 px for 64 bins, which still reads.

### Open (D49)
1. **Storage size:** about 93 MiB of spectral data per hour of audio, kept resident. Options: store the 64-bin columns only from level 1 up (−50 %), use 32 bins (−50 %), or page in by visible range. Pick before large projects; R10 decides how it is persisted beside the waveform cache.
2. `clipTint` and custom ramps: `clip`-relative stops are skipped in the LUT builder. They need a per-clip lighten ramp in the shader, which is small but not done.
3. Real keystrokes were not exercised on this machine (no keyboard access from the agent). The key path was verified through the input queue (`--selftest-keys`); Jorik should try V / Shift+V / Alt+V by hand via `run.sh`.
