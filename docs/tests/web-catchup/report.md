# Web build catch-up with main (D114–D131), 2026-12-11

Branch `claude/web-catchup-b8c57c`, from main `d61b26d`. Web build run locally only (`zig build web`,
`scripts/web-serve.py` on localhost, Chrome in the app's browser pane, plus the headless Node smoke).
Nothing deployed. No audible playback (transport never started; renders are offline).

## Result

- `zig build web`: green. `zig build test-web-smoke` (part of `zig build test`): green, now with the new
  paths below. Native suite: see **Suite** at the end.
- Before this pass the web build compiled and booted, but every request the app core forwards to its shell
  for these features ended in "Plugins (VST3, AU, CLAP) … desktop-only": the render dialog's Export,
  the File menu (Save / Save As / Open), the missing-files dialog, the crash-recovery answer, pattern
  import/export, Places ▸ Add Folder, instrument presets. R (reverse) failed with `Unsupported`.
  ⌘R / ⇧⌘R and F1–F8 never reached the app (the page let the browser have them), new files started
  empty, undo history was lost on every reload, and an `.als` opened without its samples failed with
  `Open failed: FileNotFound`.

## Feature table

Works = checked in this pass (smoke and/or browser); "shared code" = the same `src/ui` / `src/appcore` /
`src/engine` code as the desktop, compiled into the wasm, and not separately exercised here.

| Feature | Web | How checked / reason |
|---|---|---|
| **D114** Space plays from the selection | Works (shared code) | The view's transport logic; not played (no audible playback). Space is kept from the browser. |
| **D115** Keys as in Live: F1–F8 activators, ⌘R rename, ⇧⌘R render dialog | **Fixed** → works | The page now passes F1–F8, ⌘R, ⇧⌘R to the app (and stops the browser's reload / F-key defaults). Smoke: F1 toggles track 1, ⇧⌘R opens the dialog. |
| **D116** New file = one MIDI + one audio track | **Fixed** → works | `web_init` adds them; an untouched starter project is not autosaved (Recent stays clean). Smoke + shot 01. |
| **D117** Arrange + Session layout (control bar, overview, locators, right-side headers, Main at the bottom, Live browser) | Works | Shots 01, 02. Browser ▸ Places ▸ **Add Folder…** is desktop-only (the page cannot index a folder): it now says so instead of "Plugins…". |
| **D118** Arrangement edits: ←/→/↑/↓ move, ⌘D, Shift-stretch, **R reverse** | **Fixed** (R) → works | Reverse renders the reversed sample in the page into the MemFs project (`<name>-R.wav`), one undo step per clip; reversing again reuses the original (as `reverse_ctl.zig`). Smoke: ⌘A, R → "Reversed 1 clip(s)". Moves / ⌘D used in the browser for the history shots. |
| **D119** Unsaved work survives a crash | **Fixed** → works (web model) | The page already autosaved the project to IndexedDB every 3 s and on page hide; now the **history** goes with it, so a reload after a crash restores the project *and* its undo. There is no "Recover?" dialog on the web: the last project simply reopens (the recovery dialog's answer closes it if it ever shows). Browser: reload → "Restored Demo", undo depth 2, ⌘Z undid the duplicate (shot 05). |
| **D120** Missing media: search, Locate, Replace, candidates | **Fixed** → works | `src/web/missing_web.zig`: rows + offline clips after an open; Automatic Search looks through every file the page was given; **Search Folder…** = folder picker, **Locate… / Replace…** = file picker (mp3/m4a/ogg/flac decoded by the browser first); the desktop's scoring and auto-pick rule (hash, size, WAV length, name). Relinked files are copied into the project's media/. Smoke: auto-found by hash at open; Locate relinks a row; Search Folder finds renamed files. Browser: set opened without Samples → 3 rows, Search Folder → candidates, Use (shots 06, 07). Also fixed: an `.als` whose samples are absent no longer fails to open (native test added). |
| **D121** Track reordering, groups, fold, nesting | Works (shared code) | `.arrange` and `.group_track` requests run in the shared app core; ⌘G was already verified in the web parity pass. Not re-driven here. |
| **D122** Faithful Live default; every workspace and look in one menu + ⇧Space palette | Works | Fresh page opens Arrange + Session in Classic (shot 01); the top-bar grid menu lists the 6 workspaces and History ⇧⌘H (shot 09); ⌘K "3die" lists Look rows (shot 10). |
| **D123** Glass slider (macOS bubble) in Aero and 3die | Works for 3die (shared code); Aero N/A | The glass shaders are in the web renderer since R22; the 3die look renders (shot 10). There is no Aero theme file on main (`design/themes`), so there is nothing to switch to on either platform. The bubble while dragging was not captured. |
| **D124** Backups keep the last 30 undo steps | Superseded by D129 | R27 H2 removed the cap on the desktop too (`recovery.zig`); the web follows D129. |
| **D125** Specimen seeded from (tick, key) | Works (shared code) | Engine code; renders are bit-identical by construction on any path. |
| **D126** Go-aheads (release, render-parity via LiveBridge) | Not applicable | Process decisions, nothing in the product. |
| **D127** R27 undo tree / operations timeline | Works | The history DAG (H1), its persistence (H2) and the panel (H3) all run in the web build now. |
| **D128** Specimen **CLAP** seeded like the engine | Not applicable on web | No plug-in hosting in the browser (`src/plugins/web_stub.zig`). The built-in Specimen is D125. |
| **D129** History keeps every step, compressed further back | **Fixed** → works | `persist.zig` writes through a MemFs hook on wasm (`persist.Vfs`); the same tiering/sealing runs (`flushNow(…, tier = true)`); sealed segments are written to IndexedDB once. Smoke: autosave lists `history/{nodes.log,refs.bin,hot.pack}`; a reopen continues at the same undo depth and ⌘Z works. |
| **D130** Freeze plug-in tracks; .als plug-in state + automation | Freeze works; plug-ins N/A | Freeze / Unfreeze / Flatten (track menu and ⌘K) were already wired to the web's render jobs. Plug-ins cannot run in the browser: their devices keep their saved state and pass audio through, and the missing dialog counts them. A frozen plug-in track made on the desktop plays its frozen audio on the web (it is media). |
| **D131** History panel: spline timeline, branches, milestones, Save As / Save a Copy branches | Works; Save As / Save a Copy N/A | Panel, jump, fork, name, chrono run on the local history (shots 02, 05: "Session" milestone after a reload; node times are wall-clock via a new `web_wall_ms` import). The web keeps one working copy: **Save** downloads it and marks a *Saved* milestone; there is no Save As / Save a Copy to branch from. |
| Clip View, audio and MIDI | Works (shared code) | Selecting a clip shows the clip strip (Clip, WARP, Beats, Transients, Env, Transpose, Loop): shot 08. |
| Warping incl. Beats / Complex Pro HQ | Works (shared code) | `src/engine` stretch has no wasm gates; the demo set's warped clips render through the render dialog. Not compared sample-for-sample with the desktop here. |
| **MP3 / WAV export downloads** | **Fixed** (dialog) → works | ⇧⌘R renders in the page (`src/web/render_web.zig`: the desktop's plan, passes, PCM/MP3/analysis encoders) with a progress bar, ~8 ms of each frame (and from the hidden-tab timer); one file downloads as itself, several as `<song> render.zip`. render.json is kept per project. Smoke: Main → WAV; All Individual Tracks + MP3 → zip with `Main.mp3`, `Tone.wav`. Browser: 3 selected tracks, WAV + MP3 → 39 MB zip in 16 s (shots 03, 04). The older ⌘⇧E / "Export MP3" palette rows still work. |
| Crash backup storage | Works (IndexedDB) | See D119/D129. OPFS was not needed: the history is small files the existing IndexedDB autosave already copies. |
| Tracks / groups | Works (shared code) | See D121. |
| Pattern library (D94) import / export | **Fixed** → works | Export downloads `<name>.zon`; Import with no files asks the page for a `.zon` picker. |
| Plug-in hosting, MCP port, collaboration, online sounds, Places folders, Sampler Rack "Pick files…", instrument presets | Not applicable / desktop-only | File-system or native-host features; each now has its own status-line message instead of "Plugins…". |

## Screenshots (`shots/`)

1. `01-new-file-live-default.png`: fresh page, Live default, MIDI + Audio starter tracks.
2. `02-history-panel.png`: demo set after edits, History panel (⇧⌘H) with wall-clock time.
3. `03-render-dialog.png`: ⇧⌘R on a selection of three tracks, MP3 on.
4. `04-render-progress.png`: rendering in the page, progress bar.
5. `05-restored-with-history.png`: after a reload: "Restored Demo", the history with its "Session" milestone.
6. `06-missing-media-dialog.png`: the demo set opened without its samples.
7. `07-missing-media-choose-use.png`: after Search Folder: one used, two offered ("1 of 1", Use).
8. `08-clip-view-audio.png`: a selected clip and its clip strip.
9. `09-workspace-look-menu.png`: the D122 menu.
10. `10-3die-look.png`: the 3die look.

## Tests added

- `scripts/web-smoke.mjs` (runs in `zig build test` when Node is present): every wasm import must also be
  provided by **worklet.js** (the AudioWorklet's instance; this pass's first browser run caught a missing
  import there that the old check could not see); D116 starter tracks; F1 and ⇧⌘R; render dialog Main →
  WAV and All tracks + MP3 → zip; R; autosave writes `history/`, a reopen continues it and ⌘Z works;
  missing media found at open, by Locate (page asked for a file picker) and by Search Folder.
- `src/web/tests.zig`: missing-media matching over MemFs (name + WAV length, renamed file by size + hash);
  an `.als` without its samples opens with them missing; `missing_web.zig` WAV header test.
- `src/io/media_search.zig`: `fingerprintBytes` equals `fingerprintFile` (small, one and three edges).

## What's left

1. **Clicks injected without a frame in between do not select clips** (the headless smoke selects with ⌘A
   instead). Real clicks work. Not a user-facing bug, but it limits headless coverage of clip gestures.
2. **Save As / Save a Copy on the web** (D131 branches): the page has one working copy; a "Save a Copy"
   that downloads and records a copy branch would be cheap to add if wanted.
3. **No recovery prompt** on the web: the last project reopens silently with its history. If a "your
   unsaved work was restored" notice is wanted, it is a status-line change.
4. **Render speed**: renders share the page's thread (~8 ms per frame, plus a 100 ms timer when the tab is
   hidden): 16 s for the 39 MB zip above. A worker-thread render would need the engine's offline renderer in
   a second wasm instance.
5. **Warp HQ parity** was not measured against the desktop (same code; no LiveBridge, by the rules of this
   pass).
6. **The browser pane may have saved one `Demo render.zip` (39 MB) to the Downloads folder** during the
   first browser render check, before downloads were blocked in the page for the remaining checks. Delete
   it if it is there.
7. Gaps already listed in `docs/web/README.md` (collaboration, plug-ins, device choice, OPFS streaming
   for very large media).

## Suite

`perl -e 'alarm 2700; exec @ARGV' zig build test --summary all` on the branch after merging main
(`3710db5`, live-devices): **exit 0, 101/101 steps, 986/1001 tests passed (15 skipped)**. It includes the
wasm build and the extended web smoke. (Zig prints "failed command" lines for test binaries that wrote to
stderr; none failed.)
