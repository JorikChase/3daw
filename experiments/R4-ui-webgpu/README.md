# R4 experiment: Zig window + WebGPU timeline

A Zig 0.16 app that opens a native Cocoa window (no Swift, no ObjC files: `objc_msgSend` from Zig)
and draws a scrolling **200-track, 8,486-clip arrangement timeline** with WebGPU. Colours, sizes and
type sizes come from `../../design/tokens.json`. **The same source builds against wgpu-native or Dawn.**

Report: [`docs/research/R4-ui-webgpu.md`](../../docs/research/R4-ui-webgpu.md).

## Run

```sh
./fetch-deps.sh                        # wgpu-native v29.0.1.1, Dawn v20261204.172925, Inter 4.1, stb_truetype → deps/
zig build -Dbackend=wgpu --release=fast run -- --hz 120          # interactive: scroll with trackpad, click clips
zig build -Dbackend=dawn --release=fast run -- --bench 10 --hz 60
./bench.sh                             # full matrix → results/*.json, screenshots, UI tree
```

Flags: `--hz 60|120` · `--loop vsync|spin|cadisplaylink` · `--present fifo|immediate|mailbox` ·
`--bench SECONDS` (auto-scroll, then print/write stats) · `--beat-w PT` (zoom) · `--tracks N` ·
`--transparent` · `--theme dark|light` · `--screenshot out.png` · `--dump-tree out.json` ·
`--gpu-bench N` (offscreen GPU cost, no compositor) · `--out results.json` · `--size WxH` · `--root DIR`.

The benchmark window is a non-activating `NSPanel` floated above other apps (status level), so it
is composited even when a full-screen app owns the active Space. Set `R4_NO_FLOAT=1` for a plain
`NSWindow`. Samples are only taken while the window is visible.

## Layout

| File | What |
|---|---|
| `src/objc.zig` | ObjC runtime bridge, `NSWindow`/`NSPanel`, layer-hosting `NSView` + `CAMetalLayer`, scroll/click events, transparency |
| `src/vsync.zig` | CVDisplayLink → dispatch semaphore frame pacing (120 Hz panel: divider 1 = 120 fps, 2 = 60 fps) |
| `src/gpu.zig` | WebGPU renderer against the standard `webgpu.h`: one pipeline, one instanced draw per frame, readback, offscreen bench |
| `src/ui.wgsl` | SDF rounded rects + R8 glyph atlas, per-instance clip rect (no scissor batching) |
| `src/ui.zig` | Retained widget tree (9,691 nodes), viewport culling, draw emission, hit-testing, MCP-style JSON dump |
| `src/text.zig` | stb_truetype glyph atlas (Inter Regular/Medium, 3 sizes × backing scale) |
| `src/tokens.zig` | `design/tokens.json` loader |
| `src/png.zig` | Minimal PNG writer for framebuffer screenshots |
| `bundle.sh` | Wraps a binary in a minimal `.app` (LaunchServices test) |

Backend-specific code: 2 lines (`wgpuDevicePoll` vs `wgpuInstanceProcessEvents`) plus link flags.

## Licences of what gets linked

wgpu-native MIT OR Apache-2.0 (+ MIT/Apache Rust crates: naga, wgpu-core/hal, objc2 …) ·
Dawn BSD-3-Clause (+ Abseil Apache-2.0, SPIR-V tooling Apache-2.0) · stb_truetype MIT/public domain ·
Inter SIL OFL 1.1 (font file shipped beside the binary). All compatible with AGPL-3.0-or-later.
Neither prebuilt SDK ships its third-party NOTICE files: collect them before distributing binaries.
