# 3DAW for the web (WebAssembly)

Status: live at https://3die.fr/3daw/ (deployed from origin/main by `scripts/deploy-web.sh`). Web parity
pass 2026-12-08 (branch `claude/web-parity`): recording, Web MIDI, MIDI files, the requests that were
stubbed, the Session view, autosave + Recent, browser checks. Verified in Chrome; loads and renders in Safari 26.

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
- **Recording** (web parity): arm an audio track and the page connects the browser's audio input (getUserMedia, raw: no echo cancellation, noise suppression or AGC). Record writes takes into the project's `media/` in MemFs through the engine's own recorder, drained on the page's thread instead of a disk thread. Loop recording splits passes onto take lanes (D69/D75). **Monitor** in the bar mixes the input of armed audio tracks into the output (use headphones).
  - Verified with a 440 Hz test source: the take `rec-0001-t1` exports at 439 Hz zero crossings; loop record makes a take lane; no ring drops or recorder errors.
- **Web MIDI** (parity): arm a MIDI track (or click MIDI) and every input port feeds the engine's live MIDI ring, parsed like CoreMIDI (running status; SysEx and realtime skipped), with port names as per-track device filters. Recording on armed MIDI tracks makes clips; armed MIDI tracks monitor through their instrument. Verified: 4 notes recorded from injected bytes.
- **MIDI files**: `.mid` import (open, drop) through `src/io/smf.zig`, like the desktop. Verified: a 2-note file became a track.
- **Every request** the UI sends is handled like the desktop app. The desktop's own `src/app/eq_ctl.zig` (EQ v2 analyzer) and `src/app/autorec.zig` are compiled into the web build unchanged. Status gets live parameter values (rings), modulator values, gain reduction and reverb views, as `App.uiStatus` does.
  - group track (⌘G), add return, EQ band solo;
  - automation record (AUTO, touch, with gestures from built-in controls): a gain drag while playing wrote a 25-point Gain lane;
  - context menus (D81): right-click on an empty arrangement shows Add audio/MIDI track, Fit song, Customize;
  - the 3die orb launcher (D79): ring of results next to ⌘K at ≥ 1,130 pt wide (`shots/06-orb-launcher.png`);
  - analysis meters (D79) and all 14 native device kinds in ⌘K, plus Look rows.
- **Session view** (D75, parity): the `.session` requests run as on the desktop (`src/app/session_ctl.zig`, ported to the web entry). Launch / stop / scene / Stop All / Back to Arrangement go to the worklet engine, which starts them on the song-time grid (launch quantisation, sample-accurate). Capture writes launches into the arrangement; recording into a slot (armed track) trims the take to the quantisation lines, makes it the slot's clip (audio or MIDI) and launches it. Per-track session state reaches the UI through the meters.
  - Verified in Chrome (Arrange + Session, Tab): 2 scenes added; a 330 Hz test input recorded into slot 1 became `rec-0001-t1` and launched on the next bar; master meter 0.354 while it played. The track's Stop button silenced it at the next line; scene launch, Stop All and Back to Arrangement worked; Capture wrote the scene launch into the arrangement at its song position (`shots/08-session-view.png`).
- **Autosave and Recent** (parity): 3 s after a change, and on page hide, the project (project.json + media, the same files as Save) goes to IndexedDB. Media are written once. **Recent ▾** lists the projects kept in this browser (open, remove), and a reload reopens the last one (`?fresh` skips that). Verified: the demo restored after a reload with 4 tracks and 8 clips (`shots/07-restored.png`).
- **Browser check at load**: shared memory / cross-origin isolation, wasm threads, wasm SIMD, AudioWorklet and WebGPU are tested before anything loads, with a message per browser (Safari, Firefox, others) naming what is missing and how to get it. WebGPU uploads fall back to copies if a browser refuses SharedArrayBuffer sources.
- `?demo` builds a small Ableton set in the browser (synthesised drums, bass and pad) and opens it. Nothing is downloaded.
- `window.tdaw.tree()` returns the R8 MCP tree, handy for tests in the browser console.

- **Catch-up with main, 2026-12-11** (`docs/tests/web-catchup/report.md`): new files start with a MIDI and an
  audio track (D116); F1–F8, ⌘R and ⇧⌘R reach the app (D115); the render dialog renders in the page
  (`src/web/render_web.zig`, same plan and encoders as `src/app/render_ctl.zig`) and downloads one file or a
  zip; R reverses clips (D118); the project history is written next to project.json in the MemFs
  (`src/web/history_web.zig` through `persist.Vfs`), autosaved to IndexedDB and continued after a reload
  (R27 / D119 / D129, History panel D131); the missing-files dialog relinks through file and folder pickers
  and the files the page already has (`src/web/missing_web.zig`, D120); the File menu and pattern
  import/export work. `zig build test-web-smoke` drives all of these headless.

## Stubbed (desktop-only, with a message on the status line)

- VST3 / AU / CLAP plugins and the plugin sandbox (`src/plugins/web_stub.zig`: same types, no instances). Save as panel and docked editors also say so.
- The MCP port (Claude control). The tree is available in the page as `window.tdaw.tree()`.
- Collaboration (Share/Join) and online sounds / previews in ⌘K.
- Audio device choice: the browser's default output and input are used (pick them in the OS or browser).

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

Browsers:
- **Chrome / Edge 113+**: everything verified.
- **Safari 26** (26.6.2, macOS 26): loads and renders with WebGPU (60 fps), the demo set opens, and the AudioWorklet instance starts on shared memory (`shots/05-safari-26.png`). Checked through `?report` (below), not by hand. Audio output, recording and Web MIDI there were not exercised: Safari needs a click to start audio, and it has no Web MIDI (the MIDI button says so).
- **Firefox**: not installed on this machine, so not tried (installing it is a download). The load check tells Firefox users when WebGPU is off (on by default on Windows 141+; `dom.webgpu.enabled` elsewhere).

`?report` (dev): the page PUTs a JSON status line and a screenshot to `scripts/web-serve.py --report FILE --shots DIR`. That way browsers without automation access (Safari, Firefox) can be checked: `open -a Safari "http://localhost:8090/?report&demo"`.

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
- `src/core/history/persist.zig`: on wasm the history folder's files go through `persist.vfs` (the page's
  MemFs) instead of libc; the desktop path is unchanged and never compiles the hook in.
- `src/io/media_search.zig`: `fingerprintBytes` (the same size + quick hash as `fingerprintFile`, from memory).
- `src/ui/web.zig`: exports `render` (render_ui.zig).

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

1. **Collaboration**: the `collab-web` crate above, relay-only. It needs the wasm Rust target download (not approved).
2. **Safari by hand**: audio out, recording and the gesture-started worklet with a real click; Firefox on a machine that has it.
3. **⌘K parity**: online sounds (Freesound/Openverse need CORS-friendly endpoints or a proxy) and the local sample library (the File System Access API could map a folder in Chrome).
4. **Device choice and latency**: output/input device pickers (`setSinkId`, getUserMedia `deviceId`), and recording latency compensation (`AudioContext.outputLatency` + input latency are not subtracted from takes yet).
5. **Persistence beyond IndexedDB**: "save in place" to a real folder (File System Access API, Chrome); storage quota warnings; IndexedDB has no OPFS-style streaming, so large media are copied whole.
6. **Missing `.als` samples** in formats the importer cannot read (flac/mp3 inside a set) are reported missing. Decoding them in the browser first would fix that.
7. **Shared app core**: the web entry mirrors `App` helpers (group/return, autorec glue, live values, param text) instead of sharing them. Moving those into a module both use would stop drift.
8. **Memory and size**: one 2 GB maximum shared memory; media in RAM; ReleaseSmall + `wasm-opt` would shrink the module.
9. **Shortcuts browsers keep** (⌘W, ⌘T, ⌘N), file paste, multi-window (D68 detached areas).
