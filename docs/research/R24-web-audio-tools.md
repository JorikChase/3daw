# R24 — The audio tools PWA and the wasm DAW as one web product

Status: research only, 2026-12-10. Nothing here is decided and no product code changed.
Sources: Jorik's `iori/audio` (read only), this repo at `3b4517f`, and public web docs about browser APIs.
Evidence tags: **[code]** read in the source, **[ran]** run for this study, **[doc]** a project document says so,
**[web]** public docs or search results, **[infer]** my reading, not tested.

## 1. Answer in five lines

1. Keep two front-ends on one origin (`3die.fr/audio`, `3die.fr/3daw`). Share the **project data** first and the Zig DSP later. Neither app embeds the other.
2. The first step is small: a Zig importer for the PWA's `.audio.zip`, so recordings made on a phone open in 3DAW on web and desktop.
3. "Opens in the native app" means one file type plus an OS file association. A URL scheme cannot carry a local file, and `3daw://` is not a valid scheme.
4. The wasm DAW is already a real DAW in desktop Chromium. It is not yet an app (no offline, no install) and not usable by touch.
5. The best things to bring over are the wheel picker, retro capture and the gesture vocabulary. The PWA's editor stays behind: 3DAW is the editor.

## 2. Findings: the audio tools PWA

### 2.1 Shape

One shell (`index.html`) runs each tool in an iframe. `shared.js` gives every tool one tempo, one take library
(IndexedDB `audio`, 16-bit mono PCM), file import, mic, wake lock and gesture hints. There is no build step beyond
`build.py` stamping the service worker. No tool uses WebAssembly yet. **[code]**

### 2.2 Tools

All draw into one WebGL canvas per tool. **[code, `docs/<tool>.md`]**

| Tool | Audio engine **[code]** | Worth bringing | How |
|---|---|---|---|
| Tuner | `AnalyserNode` | The pitch line and dot-grid note view | Zig view on our own pitch detection (Tune already has it). Keep the JS tool as is |
| Tempo (BPM) | capture worklet, `OfflineAudioContext` | "Find this clip's tempo" (3DAW has none) | Zig analysis, later |
| Metronome | scheduled oscillators | Nothing: 3DAW has a metronome | — |
| Synth ("seed garden") | Web Audio oscillators, genes stored by name | Playing by branching and mutating a seed | Map genes to the native **Specimen** instrument; port the play surface only if Jorik wants it (Q7) |
| Analyzer | `AnalyserNode` + capture | Little: D79 added analysis meters | — |
| Practice | `worklet-player.js` (WSOLA, A–B loop, speed trainer) | The trainer (+5 % each loop pass) | A loop option in Zig, reusing our stretch |
| Recorder | capture worklet, draft chunks that survive a killed page | **Retro capture** (keep what was just played) | New Zig engine feature: a ring on armed inputs. Not found in `src/engine` |
| Editor | `OfflineAudioContext` render | Nothing | The DAW replaces it. Its file converts (§5) |
| Projects, Docs | `project.js`, `docs.html` | The format rules (§5) | Shared format |

### 2.3 Gestures and graphics

| Item | Where | Bring in? |
|---|---|---|
| **Orb launcher**: hold, drag toward a tool, release | `index.html` | Already in 3DAW's 3die look (D79, `src/ui/die.zig`) |
| **Hub dial**: hold the corner dot, drag to step through tools | `index.html` | No. Tabs and ⌘K cover it |
| **Wheel picker**: one press-drag-release sets one or more values, fling, snap, invalid-combination bounce, wheel and arrow keys | `wheel.js` (450 lines) | **Yes.** Re-implement as a Zig widget for tempo, time signature, quantise, root and scale, take choice. Helps touch and mouse |
| **Buds**: press a dot, options bloom, release picks | tools | Largely there as radial menus (D81, D89) |
| **Two hold times**, 220 ms ("other meaning here") and 350 ms (wheel) | all | Adopt as tokens for touch input |
| **Ghost-hand hints**, once each, no words | `shared.js` | Re-implement later for touch; the web tour and D96 tooltips cover desktop |
| **Dot-matrix digits and icons** | `wheel.js` | Already there as the original 3DAW Dot face (R17) |
| **E-ink dither sweep**, melting orb, shader orb | shell | Keep in the PWA. In the DAW they would need an exception to D36 (no UI animation) (Q6) |

The wheel's fling and the hint ghost are also motion, so Q6 covers them too.

### 2.4 Platform constraints already measured by the PWA **[doc, `audio/PLAN.md`, `RESEARCH.md`]**

- On iOS 27 an open microphone damages playback, so overdubbing is headphones-first.
- iOS kills a page that uses too much memory, with no error. Hence streaming from OPFS and continuous saving.
- `/audio/*` is **not** cross-origin isolated: the analytics script would be refused under COEP. Only `/audio/probe/*` is. **[code, `server_setup.sh`]**
- The plan's Stages 4–5 build "one DSP core in WASM", an engine in a worklet, a bounce that matches playback, tracks and a transport. **3DAW already has all of this in Zig.** [infer] Building it twice is the largest avoidable cost found here.

## 3. Findings: the wasm DAW

`claude/wasm-web` and `claude/web-parity` are both merged into main (`git merge-base --is-ancestor`). **[ran]**
`zig build web` compiles the desktop UI, engine and IO into one wasm module with shared memory. The same module runs
in an AudioWorklet and calls `Engine.processCycle` every 128 frames. **[code]**

Checked today on this tree: `zig build test-web` 5/5 pass; `test-web-smoke` boots in Node, draws a frame, switches
look and workspace with no panic. `3daw.wasm` is **17.9 MB, 4.6 MB gzipped** (ReleaseSafe). `docs/web/README.md`
still says 11.4 / 3.2 MB. **[ran]**

### 3.1 Works in the browser

| Works | Evidence |
|---|---|
| Full UI, all native FX, stretch, automation, Session view | `docs/web/README.md` (Chrome), shots in `docs/web/shots/` **[doc]** |
| Audio recording, loop takes, monitoring; Web MIDI; `.mid` import | README **[doc]**, `3daw.js` **[code]** |
| Open `.3daw` folder or zip, `.als` with samples, WAV/mp3/flac | `src/web/main.zig` `openPath`; `src/web/tests.zig` **[ran]** |
| Save as `<name>.3daw.zip`; export WAV | `web_save`, `web_export_wav`; `src/web/tests.zig` **[ran]** |
| Autosave and Recent in IndexedDB | `3daw.js` **[code]** |
| Safari 26 loads, renders, starts the worklet | README **[doc]**. Audio output, recording not exercised there |

### 3.2 Cannot work in a browser

| Not possible | Why |
|---|---|
| VST3 / AU / CLAP hosting | Native binaries (`src/plugins/web_stub.zig`) |
| MCP server port | A page cannot listen on a socket |
| Direct device and buffer control, driver-level low latency | `AudioContext` picks the buffer; output device choice is limited |
| Silent saving to any path | Needs a user gesture and a picked handle, and only in Chromium |
| Web MIDI on Safari / iOS | Not implemented there |
| Direct peer connections for collaboration | iroh in a browser is relay-only; the `collab-web` crate does not exist yet **[doc]** |
| Opening a project larger than memory | MemFs holds all media; shared memory max is 2 GB (`build_part.zig`) **[code]** |

### 3.3 Cheap gaps toward parity

| Gap | Size | Note |
|---|---|---|
| Offline + install: no manifest, no service worker | S | §4.4 |
| Save in place (File System Access) | S | §5.3 |
| Input latency not subtracted from takes | S | `outputLatency` + input latency **[doc]** |
| Audio unlock on iOS: resume is on `pointerdown`; `shared.js` found iOS needs a touch **end** | S | **[infer]** from `3daw.js` `startAudio`; the Audio button may still work |
| `.als` flac/mp3 samples reported missing | S | Decode in the browser first |
| Touch: one pointer only, scroll is `wheel`, pinch is ctrl+wheel, so a finger cannot pan or zoom | M | **[infer]** from `3daw.js` `installInput`; not tried on a device |
| 2 GB maximum shared memory may be refused on phones | ? | Untested; needs a device |
| Online sounds in ⌘K | M | Needs CORS or the VPS relay |

**The usable subset** [infer]: desktop Chrome/Edge, the whole DAW minus the table in §3.2. iPad: open, play, mix and
light editing once touch scroll exists. iPhone: not the DAW UI; the PWA tools are the phone product.

## 4. Architecture options

### 4.1 Compared

| | (a) PWA shell hosts the DAW | (b) DAW hosts the PWA tools as panels | (c) Shared data and core, two front-ends |
|---|---|---|---|
| How | DAW is a ninth iframe | DOM iframes laid over the WebGPU canvas | Two apps on `3die.fr`, one format, one handoff; shared Zig DSP later |
| Look and gestures | PWA frame around a desktop UI; hub corner and portrait lock clash with it | Two UI systems on one screen | Each stays coherent |
| Isolation | `/audio/*` must send COOP+COEP, so analytics goes | Same, because the tools frame under the DAW | Neither side changes |
| Audio | Two contexts, one must be suspended | Two contexts running together | One page, one context |
| Desktop app | No gain | Panels exist only on web (breaks D9, UI written once) | Format and DSP gains reach desktop |
| Phone | PWA load grows by the whole DAW | DAW UI must work on a phone | PWA stays small |
| First step | M | L | **S** |

**Recommend (c).** It still feels like one product: a DAW tile in the PWA's wheel that navigates to `/3daw/`, and a
way back. (a) can come later, if the DAW becomes usable by touch. (b) is not recommended.

### 4.2 Passing a project between the two

Same origin means both pages can read the same IndexedDB and OPFS. **[web]** So the PWA writes the export zip into a
small handoff store and navigates to `/3daw/?import=<key>`; the DAW reads it, imports and deletes it. No server, no
upload. **To verify on iOS:** `/3daw/` is outside the installed PWA's scope (`/audio/`), so iOS may open it in an
overlay browser whose storage differs. If so, serve the DAW under the PWA's scope, or fall back to a saved file.

### 4.3 AudioWorklet versus the wasm audio thread

They are the same browser thread type. The PWA's worklets are small JS processors; the DAW's is the Zig engine on
shared memory (needs SharedArrayBuffer, so isolation). Under (c) they never run in one page. Later, the PWA can load
a **small, separate** Zig wasm (player, stretch, synth voice) without shared memory and so without isolation;
shared memory is only needed when the page and the worklet exchange data lock-free. **[infer]** Note the PWA's rule
"MIT or BSD only in the shipped core" against 3DAW's AGPL (Q5).

### 4.4 Service worker and offline

- Today only `/audio/` has a worker: cache-first, refreshed in the background. **[code, `sw.js`]**
- The DAW needs its own, scoped to `/3daw/`. JS, wasm and themes must switch **together**: precache a versioned set and
  never refresh single files, or a new `3daw.js` meets an old `3daw.wasm`. Do not copy the PWA's per-file refresh.
- Cached responses keep their headers, so COOP/COEP survive offline if they were present when cached. **[web]**
- Cost: about 18 MB stored. Ask for persistent storage; keep the cache apart from projects.

### 4.5 SharedArrayBuffer, COOP, COEP

- `/3daw/*` already sends `same-origin` + `require-corp`. **[code, `server_setup.sh`]**
- Safari does not support COEP `credentialless`, so every subresource needs CORP or CORS. **[doc, PWA research]**
- Embedding an isolated DAW needs an isolated **top** page, and every frame under it needs COEP. This is the hidden
  price of (a) and (b).
- A plain link between the two pages needs nothing. `same-origin` COOP only cuts `window.opener`.

## 5. Save once, open on web and desktop

### 5.1 One document, two containers

| Container | Use |
|---|---|
| `Name.3daw/` (folder: `project.json` + `media/`) | Desktop working copy, unchanged |
| `Name.3dawz` (the same, as a stored ZIP) | What gets saved, sent and double-clicked. Web and desktop both open it |

Today web Save already writes a stored zip of the folder, but named `.3daw.zip`, which no OS can associate and the
desktop app does not read (the zip code is in `src/web/zip.zig`). Moving it to `src/io` closes both. **[code]**
R10 and R6 propose a later Loro-based layout; the two containers carry over unchanged.

### 5.2 `project.js` against the 3DAW format

| | PWA `audio-project` v1 | `3daw-project` v9 | Converting PWA → 3DAW |
|---|---|---|---|
| Container | `project.json` + `takes/*.wav`, stored zip | `project.json` + `media/`, stored zip | Same container; dispatch on `format` |
| Time | samples at 48 kHz, or 960 ticks/quarter | 705 600 ticks/quarter | Ticks × 735, exact. Samples go through the tempo |
| Audio clip position in source | `off`, `span` (samples) | `offset` (frames), `length` (ticks) | Direct for unwarped clips |
| Ids | strings | integers | Re-number; keep a table |
| Audio | 16-bit mono WAV, SHA-256 | any WAV, media table | Copy |
| Clip gain, fades, warp | `gain`, `fadeIn/Out`, `curve`, `warp` | `gain_db`, `fade_*`, `warp` | Map; fade curve and warp modes approximate |
| Reverse | `rev` flag | not a stored clip field | Render a reversed media file |
| MIDI notes | `[start, length, pitch, velocity]` | notes with expression | Direct |
| Effects | `{type, v, on, params}` | typed device kinds | Map the seven planned types; report the rest |
| Synth patches, racks | genes by name, 64 pads | Specimen, Drum Rack | Later |
| Unknown fields | **preserved** | **dropped on save** (struct mirror) | One-way import in v1 |
| Newer version | refused | refused | — |

So **do not** make the PWA's file and 3DAW's file one format yet. The PWA keeps its document; 3DAW imports it, like
`.als`. Sending a project back to the phone would need unknown-field preservation or an exporter (Q2).

### 5.3 Saving from a browser

| Browser | Save | Reopen |
|---|---|---|
| Chrome, Edge (desktop) | `showSaveFilePicker`, keep the handle, ⌘S writes in place | Handle can be kept in IndexedDB; permission is asked again **[web]** |
| Safari, Firefox | Download `Name.3dawz` | File input or drop |
| iOS / iPadOS | `navigator.share({files})` from a tap, else download (the PWA does this already) **[code]** | File input with no `accept` filter, as `shared.js` found |

Always feature-detect. A folder picker (`showDirectoryPicker`) could write `Name.3daw/` straight to disk in Chromium,
but only the single file is worth the code. IndexedDB autosave stays as the safety net.

### 5.4 Handing off to the native app

- **A page cannot** launch an app with a local file, learn where a download landed, or detect whether an app is installed. **[web]**
- **File association is the route.** Save `.3dawz`, then open it from the downloads list or the file manager. Needed:
  - macOS: `CFBundleDocumentTypes` + `UTExportedTypeDeclarations` in `scripts/package.sh` (the `.3daw` folder as a package type, `.3dawz` as a file), and an `application:openURLs:` handler. The app takes only `--project` today and its `Info.plist` declares no types. **[code]**
  - Linux: `.desktop` file + MIME XML. Windows: registry entries from an installer.
- **URL scheme:** a scheme must start with a letter, so `new URL("3daw://x")` throws. **[ran]** Use `tdaw://`. It suits
  join links and `tdaw://open?url=https://…` for a project that is already online, which means uploading it. Not in v1.
  Any handler must treat the URL as hostile: https only, confirm before opening, never a local path.
- **Not recommended:** the page posting the project to a local port. The only listener is the MCP control surface,
  and browsers gate loopback access behind a permission prompt.
- **No app on the machine:** show nothing clever. Say "Saved Name.3dawz — open it in 3DAW (get it) or keep working
  here". The same file reopens in the web build, so nothing is lost.

### 5.5 Manifest members

| Member | Use for | Support **[web]**, check again before building |
|---|---|---|
| `file_handlers` | Installed web 3DAW opens `.3dawz`, `.als`, audio; read `launchQueue` | Chromium desktop only |
| `protocol_handlers` | `web+tdaw:` (only `web+` and lowercase letters, so not `web+3daw`) | Chromium, installed app |
| `share_target` | "Share to Audio Tools / 3DAW" with a file; needs a POST handler in the service worker | Android, ChromeOS. **Not iOS** |

None of the three helps on iPhone or iPad. There the paths are the file picker and the share sheet going out.

## 6. Recommendation and phased plan

Take (c). Keep the PWA in `iori`; put format and DSP work in this repo.

| Phase | What | Done when | Size |
|---|---|---|---|
| **P1** | `.audio.zip` importer in `src/io` (audio tracks, takes, clips, tempo; report what was skipped). Move `zip.zig` there | A zip exported by the PWA opens on web and desktop with clips in place; native test | **S** |
| P2 | `.3dawz`: web Save writes it, desktop opens it; macOS file types + open handler | Save on web, double-click, the app opens it | M |
| P3 | Web saving (save in place, share, download); "Open in 3DAW" in the PWA's projects page; DAW tile in its wheel | Phone take → DAW without handling a file, or one file where storage is split | S |
| P4 | DAW web as an app: manifest, versioned service worker, `file_handlers`; iOS audio unlock | Opens offline; audio starts on iPad | M |
| P5 | From the PWA into Zig, one at a time: wheel picker, retro capture, loop trainer, clip tempo detection | Each with a test (D22) | S–M each |
| P6 | Touch pan and zoom; iPad subset | Tried on Jorik's iPad | M |
| P7 | PWA engine on a small Zig wasm instead of a second engine | Decided at the PWA's Stage 4, before it is built | L |

P7 is the one with a deadline: the question is cheap now and expensive after the PWA's engine exists.

No experiment was built for R24. The cheapest next evidence is two device checks on an iPad: does `3die.fr/3daw/`
start and play, and does a store written at `/audio/` appear at `/3daw/` from the installed PWA.

## 7. Proposed SPEC text

> **Web.** 3DAW on the web and the audio tools are two apps on one origin. They exchange projects, not UI.
> A project travels as `Name.3dawz`, a stored ZIP of the `.3daw` folder, which web and desktop open alike.
> The desktop app registers `.3dawz`, `.3daw` and the `tdaw:` scheme. 3DAW imports audio tools projects
> (`.audio.zip`) one way and reports what it could not carry over. Nothing is uploaded to move a project.

## 8. Questions for Jorik

1. **Q1.** Two linked apps (recommended), or one app with the DAW inside the PWA shell?
2. **Q2.** Is phone → DAW one way enough for now, or must a project come back to the phone?
3. **Q3.** `.3dawz` for the single file, or another name?
4. **Q4.** `tdaw://` for the scheme, since `3daw://` is not valid?
5. **Q5.** May 3DAW's Zig DSP ship in the PWA? It means AGPL for that wasm, or dual-licensing code you wholly own (not code derived from others), against the PWA's "MIT or BSD only".
6. **Q6.** May the DAW have finger-driven motion (wheel fling, hint ghost)? D36 says no UI animation.
7. **Q7.** Should the seed garden synth come into 3DAW as a way to play Specimen, or stay a PWA toy that feeds takes?
8. **Q8.** On iPhone, is the DAW out of scope, with the PWA as the phone product?
9. **Q9.** Should `/audio/` drop its analytics script so it can be cross-origin isolated? Not needed for (c).

## 9. Sources

- Web search, 2026-12-10: [showSaveFilePicker support](https://caniuse.com/mdn-api_window_showsavefilepicker),
  [saving a file](https://web.dev/articles/files/save-a-file),
  [file_handlers](https://developer.mozilla.org/en-US/docs/Web/Progressive_web_apps/Manifest/Reference/file_handlers),
  [PWA protocol handlers](https://developer.chrome.com/docs/web-platform/best-practices/url-protocol-handler),
  [share_target support](https://caniuse.com/mdn-manifests_webapp_share_target),
  [WebKit bug 194593](https://bugs.webkit.org/show_bug.cgi?id=194593).
  Search summaries, not full pages; the `web+`, IndexedDB and cache-header points also rest on general platform knowledge.
- In this repo: `docs/web/README.md`, `src/web/`, `src/io/project_file.zig`, `src/app/main.zig`, `scripts/package.sh`, R10, R17.
- Jorik's PWA: `audio/{index.html, shared.js, wheel.js, project.js, sw.js, worklet-*.js, PLAN.md, RESEARCH.md, docs/}`; `server_setup.sh` for headers.
