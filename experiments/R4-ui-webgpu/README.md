# R4 experiment: Zig window + WebGPU timeline

A Zig 0.16 app that opens a native Cocoa window (no Swift, no ObjC files: `objc_msgSend` from Zig)
and draws a scrolling **200-track, 8,486-clip arrangement timeline** with WebGPU. Colours, sizes and
type sizes come from `../../design/tokens.json`. **The same source builds against wgpu-native or Dawn.**

Report: [`docs/research/R4-ui-webgpu.md`](../../docs/research/R4-ui-webgpu.md).

## Run (one command)

```sh
./run.sh
```

Fetches the SDKs/fonts on first run (needs the `gh` CLI), builds with Dawn (D40), and opens the
timeline in **Rainbow** view (D28 default). Keys (D49): **V** cycles the timeline view mode
(Clip colour → Rainbow → 3-band → Spectrogram) · click a clip, then **Shift+V** cycles that clip's
override (none → each mode → none) · click a track header, then **Alt+V** cycles the track override ·
**Esc** quits. Overrides show a badge in the clip header (accent = the clip's own override, dim =
inherited from the track) and a mode chip in the track header. The active global mode is shown in
the top bar. Trackpad scrolls. Extra flags pass through: `./run.sh --mode spectrogram`,
`./run.sh --audio ~/Music/loops` (WAV: 16/24/32-bit int or float, any rate/channels).

## Other runs

```sh
./fetch-deps.sh                        # wgpu-native v29.0.1.1, Dawn v20261204.172925, Inter 4.1, stb_truetype → deps/
zig build -Dbackend=wgpu --release=fast run -- --hz 120          # interactive: scroll with trackpad, click clips
zig build -Dbackend=dawn --release=fast run -- --bench 10 --hz 60
./bench.sh                             # renderer matrix → results/*.json, screenshots, UI tree
./bench-modes.sh                       # D49 view modes: per-mode frame times, GPU cost, screenshots, key self-test
```

Flags: `--hz 60|120` · `--loop vsync|spin|cadisplaylink` · `--present fifo|immediate|mailbox` ·
`--bench SECONDS` (auto-scroll, then print/write stats) · `--beat-w PT` (zoom) · `--tracks N` ·
`--transparent` · `--theme dark|light` · `--screenshot out.png` · `--dump-tree out.json` ·
`--gpu-bench N` (offscreen GPU cost, no compositor) · `--out results.json` · `--size WxH` · `--root DIR` ·
D49: `--mode clip|rainbow|3band|spectrogram` · `--mixed` (demo track/clip overrides) ·
`--ramp spectrum|heat|ice` (rainbow/3-band ramp) · `--spectro-ramp heat|spectrum|ice` ·
`--audio DIR` · `--scroll X,Y` (with `--screenshot`: one-shot capture, then exit) ·
`--selftest-keys` (drives click + V / Shift+V / Alt+V through the input queue and checks the result).

The benchmark window is a non-activating `NSPanel` floated above other apps (status level), so it
is composited even when a full-screen app owns the active Space. Set `R4_NO_FLOAT=1` for a plain
`NSWindow`. Samples are only taken while the window is visible.

## Layout

| File | What |
|---|---|
| `src/objc.zig` | ObjC runtime bridge, `NSWindow`/`NSPanel`, layer-hosting `NSView` + `CAMetalLayer`, scroll/click events, transparency |
| `src/vsync.zig` | CVDisplayLink → dispatch semaphore frame pacing (120 Hz panel: divider 1 = 120 fps, 2 = 60 fps) |
| `src/gpu.zig` | WebGPU renderer against the standard `webgpu.h`: one pipeline, one instanced draw per frame, readback, offscreen bench |
| `src/ui.wgsl` | SDF rounded rects, R8 glyph atlas, and audio clip bodies drawn per pixel in 4 view modes from storage buffers; per-instance clip rect |
| `src/ui.zig` | Retained widget tree (9,691 nodes), viewport culling, draw emission, hit-testing, MCP-style JSON dump |
| `src/text.zig` | stb_truetype glyph atlas (Inter Regular/Medium, 3 sizes × backing scale) |
| `src/tokens.zig` | `design/tokens.json` loader, incl. `waveform` presets → 256-entry log-Hz ramp LUTs |
| `src/audio.zig` | D49 data: synthesised assets per track type or WAVs, 2048-pt FFT analysis per 256-sample slice, multi-resolution pyramid, GPU packing |
| `src/png.zig` | Minimal PNG writer for framebuffer screenshots |
| `bundle.sh` | Wraps a binary in a minimal `.app` (LaunchServices test) |

Backend-specific code: 2 lines (`wgpuDevicePoll` vs `wgpuInstanceProcessEvents`) plus link flags.

## Licences of what gets linked

wgpu-native MIT OR Apache-2.0 (+ MIT/Apache Rust crates: naga, wgpu-core/hal, objc2 …) ·
Dawn BSD-3-Clause (+ Abseil Apache-2.0, SPIR-V tooling Apache-2.0) · stb_truetype MIT/public domain ·
Inter SIL OFL 1.1 (font file shipped beside the binary). All compatible with AGPL-3.0-or-later.
Neither prebuilt SDK ships its third-party NOTICE files: collect them before distributing binaries.
