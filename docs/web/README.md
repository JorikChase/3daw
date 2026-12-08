# 3DAW for the web (WebAssembly)

Status: works locally in Chrome, 2026-12-08 (branch `claude/wasm-web`). Not deployed. The target host is
`3daw.3die.fr`; nothing has been published and DNS is untouched.

![Ableton set opened in the browser, playing, Reverb panel](shots/02-ableton-set.png)

## What it is

`zig build web` compiles the desktop code to **one wasm module with shared memory** (wasm threads):

| Piece | Code | Notes |
|---|---|---|
| UI | `src/ui` unchanged: view, layout kit, themes, text atlas (stb_truetype), `ui.wgsl` | Classic look by default; ⌘K and the theme switch work |
| Engine | `src/engine` unchanged: graph, renderer, native FX, stretch, automation | Runs in an **AudioWorklet** instance of the same module on the same memory |
| Files | `src/io` unchanged: project save/load, WAV import, `.als` import | Runs against `MemFs`, an in-memory `std.Io` |
| Platform | `src/web/` (~2,700 lines Zig + JS, incl. a 250-line copy of std's BrkAllocator) | Entry `main.zig`, `memfs.zig`, `zip.zig`, `alloc.zig`, `static/{index.html, 3daw.js, worklet.js, demo.js}` |

The page instance is the UI/control thread: input → `ui.View` → requests → `core.History` and the engine's
lock-free publish. The worklet instance gets its own stack and TLS (`web_thread_init`) and calls
`web_audio_process` → `Engine.processCycle` every 128 frames. That is the same function CoreAudio's IOProc
calls on the desktop, so the audio thread never allocates or locks. The page renders the draw list with
browser WebGPU through the same pipeline as `src/ui/gpu.zig`, compiling `ui.wgsl` as shipped.

## What works (verified in Chrome via the built-in browser)

- **Real UI**, Classic look:
  - transport, arrangement, waveforms (D49 summaries uploaded to storage buffers), device panels;
  - ⌘K with a web provider: devices, actions, tracks;
  - the Classic/Console toggle.

  Measured in Chrome (1440×900 @2x): frame cost p50 **0.13 ms** idle and **0.38 ms** playing, p99 1.1 ms; about 1.3k instances. Shots: `shots/01-empty.png`, `02-ableton-set.png`, `03-cmdk.png`, `04-eq.png`.
- **Audio in an AudioWorklet**, on shared memory (wasm threads + SharedArrayBuffer):
  - play, stop, locate and loop; meters move;
  - **native FX** added from ⌘K: Reverb (wet tail measured in an export), EQ, Shaper, Compressor, Delay, Saturator, Limiter, Multiband, Tune;
  - **stretch**: WARP on + 12 semitones turns a 220 Hz tone into 440 Hz, zero-cross count measured in an export.
- **Open**: Open… / Open folder… / drag and drop onto the window.
  - a `.3daw` project folder, or a `.3daw.zip`;
  - an Ableton `.als`, with its set folder so `Samples/` resolve: tracks, clips, tempo and samples come through `src/io/als.zig`;
  - audio files: WAV directly; mp3/m4a/ogg/flac decoded by the browser to WAV first. Dropped files land on the track and at the time under the pointer.
- **Save** (⌘S): downloads `<name>.3daw.zip`, which unzips to a desktop project folder (`project.json` + `media/`). Reopening that zip in the browser round-trips.
- **Export WAV** (⌘⇧E): the offline renderer (the desktop's `render_offline`) writes a 24-bit stereo WAV download.
- `?demo` builds a small Ableton set in the browser (synthesised drums, bass and pad) and opens it. Nothing is downloaded.
- `window.tdaw.tree()` returns the R8 MCP tree, handy for tests in the browser console.

## Stubbed (desktop-only, with a message on the status line)

- VST3 / AU / CLAP plugins and the plugin sandbox (`src/plugins/web_stub.zig`: same types, no instances). Save as panel and docked editors also say so.
- The MCP port (Claude control). The tree is available in the page as `window.tdaw.tree()`.
- MIDI hardware (CoreMIDI). Web MIDI later.
- CoreAudio devices and recording: no microphone input yet. Record says so.
- Collaboration (Share/Join) and online sounds / previews in ⌘K.

## Build and serve

```bash
zig build web
```

```bash
python3 scripts/web-serve.py 8090
```

Open `http://localhost:8090` (or `http://localhost:8090/?demo`). The serve script adds the headers below.
`--shots docs/web/shots` also accepts `PUT /__shots/*.png` for screenshots (`await tdaw.shot('x.png')` in
the console); that endpoint is for local development only.

Other build commands:
- `zig build web -Dweb-debug=true` makes a Debug wasm.
- `zig build test-web` runs MemFs, the zip round trip, project save/load/import and `.als` import natively, as part of `zig build test`.
- `zig build test-web-smoke` builds the wasm and boots it headless in Node (`scripts/web-smoke.mjs`): every wasm import must exist in `3daw.js`, then `web_init`, frames, ⌘K → "Look: Field", a workspace switch, no panic. Also part of `zig build test` (the wasm compile always; the smoke when `node` is on PATH).

## Hosting headers (3daw.3die.fr)

Wasm threads need **cross-origin isolation**, so every response must carry:

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

Also:
- serve `.wasm` as `application/wasm`;
- `.js` as `text/javascript`;
- HTTPS only (secure context for WebGPU, AudioWorklet and SharedArrayBuffer).

Any third-party resource (none today) would need CORP/CORS headers. Size: `3daw.wasm` is 11.4 MB (ReleaseSafe), 3.2 MB gzipped. Enable gzip or brotli for `.wasm`.

Browsers: Chrome/Edge 113+ (WebGPU). Safari 26+ should work but is untested. Firefox has WebGPU in recent versions, also untested.

## Changes outside src/web (all gated, desktop unchanged)

- `src/core/rt.zig`: `rt.Atomic(T)` is `std.atomic.Value`, except 64-bit values on wasm32 (Zig allows 32-bit atomics only there), where it is a spin-locked cell. Used for the engine's and analyzer's u64/i64 atomics.
- `src/engine/engine.zig`, comptime `is_wasm`:
  - no recorder thread;
  - no CoreAudio or mach timebase;
  - `start`/`stop` are no-ops.
- `src/engine/render.zig`, `src/ui/areas_view.zig`: `@intCast` on u64 indices (32-bit usize).
- `src/io/{als,project_file,wav}.zig`: read limit `@min(4 GiB, maxInt(usize))`.
- `src/ui/text.zig`: `Atlas.initBytes`, and no `stdio.h` on wasm.
- `src/ui/web.zig`: a module root.
- `src/ui/theme.zig`, `layout/kit.zig`, `layout/panels.zig`, `areas_view.zig`: libc calls declared as plain `extern fn` (the page implements them). ZON hot reload skips folder polling on wasm.
- `src/plugins/web_stub.zig`: a new file.

## Collaboration (investigation only)

- **libcollab does not build for wasm32 as it is, and was not built.** No wasm32 Rust target is installed here; adding one (`rustup target add wasm32-unknown-unknown`) is a download, so it was not done. From the sources (`src/collab/Cargo.toml`, the crates in `~/.cargo/registry`):
  - it is a C-ABI `staticlib` (76 exported functions) for Zig, on multi-threaded tokio (`rt-multi-thread`, `fs`);
  - it uses `iroh_blobs::store::fs::FsStore` (redb on disk);
  - none of that exists on `wasm32-unknown-unknown`.
- **iroh through a relay: supported by iroh 1.6 itself.**
  - iroh 1.6 has a `wasm_browser` build (269 cfg gates; `getrandom/wasm_js`, `wasm-bindgen-futures`).
  - In the browser it drops UDP, hole punching and local addresses, and connects **relay-only over WebSocket**.
  - So browser ↔ desktop sessions would always go through the relay (n0 or our own): no direct path.
- **Loro** (the CRDT) builds for wasm.
- **iroh-blobs** has an in-memory store, but its default `fs-store` feature has to be turned off.
- **Path** (not done):
  - a separate `collab-web` crate: wasm-bindgen, a single-threaded runtime (n0-future), `MemStore`, relay-only endpoint;
  - its own wasm module, talking to ours through JS with the same op bytes as `ffi.zig`;
  - then build and test it after the toolchain download is approved.

## Remaining gaps (ranked)

1. **Recording and live input**: getUserMedia into a worklet input ring. The engine's record path is in place; it needs the disk thread replaced by a main-thread drain into MemFs.
2. **Persistence**: the project lives in memory, and a reload loses unsaved work (workspaces persist via localStorage). Next steps:
   - OPFS-backed MemFs, or IndexedDB autosave;
   - the File System Access API, for "save in place" in Chrome.
3. **EQ analyzer and spectra**: `ui.EqProvider` is not wired (needs `app/eq_ctl.zig`'s engine taps), so the EQ shows its curve but no spectrum.
4. **Collaboration**: the `collab-web` crate above, relay-only.
5. **⌘K parity**: online sounds (Freesound/Openverse need CORS-friendly endpoints or a proxy), local sample library, plugin list (desktop only), MIDI import.
6. **MIDI**: Web MIDI for hardware input; `.mid` import is not wired (`src/io/smf.zig` is ready).
7. **Missing `.als` samples** in formats the importer cannot read (flac/mp3 inside a set) are reported missing. Decoding them in the browser before import would fix that.
8. **Memory and size**:
   - one 2 GB maximum shared memory;
   - media stays in RAM (it does on the desktop too);
   - ReleaseSmall + `wasm-opt` would shrink the 11 MB module.
9. **Clipboard paste of files**, multi-window (D68 detached areas) and the `Cmd+W`/`Cmd+T` shortcuts, which browsers keep for themselves.
10. **Safari and Firefox testing**; worklet underrun reporting on the status line.
