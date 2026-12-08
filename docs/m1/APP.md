# APP — 3DAW app (M1, integrator)

Status 2026-12-05: windowed app (WS-D `ui.Window`) + MCP server + engine working; `--headless`
keeps the windowless loop. `zig build test` green (75 pass, 1 skipped opt-in device test),
`zig build test-app-ui` green (opt-in, real window), `zig build` green. Nothing committed.

## Files

| File | What |
|---|---|
| `src/app/app.zig` | `App`: owns `core.Project`, `core.History`, `io.MediaStore`, `engine.Engine`, project folder, optional `ui.Window`. Implements every `mcp.Host` method incl. `ui_*` through the window. `frame(&mailbox)` = MCP jobs + takes + publish; `uiStep()` = one window frame with its requests applied. |
| `src/app/summaries.zig` | `ui.SummaryProvider` backed by `io.summary.build`, per MediaId, built on worker threads (never on the UI thread), cache reset on project open. |
| `src/app/main.zig` | `3daw` entry: window (display-paced) or `--headless` 120 Hz loop, MCP server, discovery file, SIGINT/SIGTERM/window-close shutdown, `--stats`; `3daw mcp` stdio bridge. `uiFrame()` calls `app.uiStep()`. |
| `src/app/build_part.zig` | `app` module (imports `ui`), `3daw` exe, `run`, `test-app` (in `test`), `test-app-ui` (opt-in). |
| `tests/app/flow.zig` | Headless end-to-end: real App + real MCP server (ephemeral port) + HTTP client; recorded-take test. |
| `tests/app/ui_flow.zig` | Windowed end-to-end over MCP (`ui_click`/`ui_key`/tree/screenshots); writes `docs/m1/shots/`. |

## How to run

```
zig build                                   # zig-out/bin/3daw (window needs src/ui/fetch-deps.sh once)
zig build run                               # = zig-out/bin/3daw: window + audio + MCP on 7480
zig-out/bin/3daw                            # run from the repo root (or --root DIR: design/, src/ui/deps)
                                            # new session in $TMPDIR/3daw/session-<pid>/Untitled.3daw
zig-out/bin/3daw --headless                 # no window (ui_* tools answer Unsupported)
zig-out/bin/3daw --stats                    # print fps / frame-interval p50/p99 on exit
zig-out/bin/3daw --project ~/Music/Song.3daw   # opens it if project.json exists, else new project there
zig-out/bin/3daw --port 7481 --no-audio     # other port; offline-only engine
zig-out/bin/3daw --no-plugin-scan           # skip the startup plugin scan (default in test runs:
                                            #   --prefs, TDAW_NO_PLUGIN_SCAN=1 or a HOME override)
zig-out/bin/3daw mcp [--url http://127.0.0.1:7480/mcp]   # stdio bridge (finds a running instance)
zig build test-app                          # app end-to-end tests (headless, part of `test`)
zig build test-app-ui                       # windowed MCP test + docs/m1/shots/*.png (opt-in)
```

On start it prints the project folder and the MCP URL. If the window cannot open (no Dawn SDK),
it says so and runs headless. If the audio device fails to open, it says so and continues offline-only (all edits and `render_offline` still work). Ctrl-C stops it cleanly
(server stopped while the mailbox is still serviced, discovery file removed).

## Connecting Claude Code to a running 3DAW

`.mcp.json` in the project you run Claude Code from (`.mcp.json` is git-ignored here):

```json
{
  "mcpServers": {
    "3daw": { "type": "http", "url": "http://127.0.0.1:7480/mcp" }
  }
}
```

or `claude mcp add --transport http 3daw http://127.0.0.1:7480/mcp`. For stdio-only clients:
`{ "mcpServers": { "3daw": { "command": "/path/to/zig-out/bin/3daw", "args": ["mcp"] } } }`.
If 7480 was taken, the server falls back to an ephemeral port: use the URL it prints.

## Behaviour

- **One edit path:** `applyCommand` → `History.do(…, 0)` → `syncEngine` (publish when
  `project.revision` changed). `applyCoalesced(cmd, key)` is there for UI drags.
- **Media is outside undo** (core rule). Undo/redo re-append media entries the restored snapshot
  lacks, so MediaIds and `media/NNNN-*.wav` names are never reused.
- **Recorded takes:** each frame `drainRecorded` → `Take.commit` → `History.do(add_clip)` →
  publish. A take whose track was removed meanwhile keeps its media and logs an error.
- **save:** to the current folder = write `project.json`; to another folder = Save As (copies
  `media/` files, then the app continues in the new folder, and takes go there).
- **open:** loads project + media into a new store, resets history and loop, republishes. The old
  store is kept until exit (the audio thread may still read the previous graph for one cycle).
- **status:** engine snapshot; meters converted to dB; loop state tracked by the App.
- **Window frame (`uiStep`):** summaries sync → `ui.Window.frame(&project, status)` (status from
  the engine snapshot: playhead, play/record, loop, per-track meters matched by track id, master)
  → each `ui.Request`: `.edit` → `History.do(cmd, coalesce)` (one undo step per drag), `.undo/.redo`
  → App (media kept), `.transport` → engine (`toggle_play` from the snapshot, `toggle_loop` with a
  4-bar default loop when none is set), `.import` (file drop) → `importWav` + a clip at the drop
  point (new track named after the file when dropped on empty space) → engine publish.
- **EQ curve:** `ui.ResponseFn` wraps `dsp.eq.curveDb` (the engine's own EQ maths).
- **ui_\* tools:** `ui_get_tree` = `Window.tree` (full tree, incl. off-screen nodes with
  `visible:false`). `ui_click {id}` clicks the centre of the node's bounds, `{x,y}` a point;
  `ui_key` maps names (`v`, `space`, `z`, `t`, `l`, `delete`, `backspace`, `escape`/`esc`,
  `enter`/`return`, `home`, arrows) + mods. Input goes through `Window.inject` (the OS input
  queue), and the tool runs one UI frame before returning, so the edit is applied (and visible in
  `project_get`) when the call returns. `ui_screenshot {id?}` = PNG of a fresh frame, cropped to
  the node. All `Unsupported` with `--headless`.
- Paths from MCP are absolute or relative to the app's cwd.

## Tests (`zig build test-app`, 2 tests)

1. MCP flow against the real App: generates a 110 Hz saw (48 k mono, −12 dBFS) and a noise burst
   (44.1 k stereo, ≤ −12 dBFS, so SRC runs); `media_import` ×2 (+ missing-file error),
   `track_add` ×2, `clip_add` ×3, `clip_move`, `device_add` eq, `eq_set_band` (full + partial),
   `track_set_pan`, undo/redo (incl. undo-all keeps media), status/loop, `project_save` (Save As)
   → `project_open` (history reset), `render_offline` → WAV. Null test vs `engine.renderToBuffers`
   of the saved folder loaded fresh from disk, and vs the live App project: **bit-exact** (peak
   diff 0; threshold −120 dBFS; signal peak −3.7 dBFS).
2. Recorded take: arm + input 1, record, inject input through `Engine.processCycle`, stop; the
   App frame path commits it as a clip at the record position; undo removes the clip and keeps
   the media; redo restores it; render matches the input to 24-bit precision.

3. `test-app-ui` (opt-in; skips if the window cannot open): the test thread is the UI thread
   (real App + window, engine offline-only, float panel), a client thread drives the real MCP
   server: `media_import` ×2, `track_add` ×2, `clip_add` ×3; `ui_click` the clip (tree shows
   `selected`), `ui_key` Shift+V until the clip override is `spectrogram` (project + tree
   `view_mode`/`view_override`), `ui_click` track 2's M (project `mute`, tree `checked`/`muted`),
   Cmd+Z / Cmd+Shift+Z through `ui_key`, click track 1's header (selected), click
   `device_panel.add_eq` (device created), click band 4's chip (band on), partial `eq_set_band`.
   Screenshots: `docs/m1/shots/01-empty.png`, `02-song.png`, `03-spectrogram-override.png`,
   `04-eq-panel.png` (re-encoded with `sips`: ~100 KB each instead of 16 MB).

Real binary checked (window + device, nothing played): `tools/list`, `track_add`, `ui_get_tree`
via curl; SIGINT → clean exit, discovery file removed. `--stats`: **119.0 fps**, frame interval
p50 8.32 ms / p99 9.13 ms on the 120 Hz display (small project). "frame work" in `--stats` includes
the present, so it is not CPU cost. WS-D's `zig build bench-ui -- --seconds 5 --mode mixed`
(200 tracks, 8.5 k clips, same `ui.Window`): **120.0 fps**, 0 missed, p99 8.79 ms, CPU p50 0.34 ms.

## Gaps

- No 200-track bench of the *app* binary itself (no generated-project mode); `bench-ui` drives the
  same `ui.Window`, and `--stats` measures the real app loop.
- `ui_click {id}` on a node scrolled out of view clicks its (off-screen) centre: scroll first.
- Drags (fader, clip move, EQ handles) have no MCP tool; use the command tools.

## Asks for WS-D (src/ui), none blocking
- `png.zig` stores pixels uncompressed (16 MB per 2560×1600 screenshot, also over MCP as base64):
  zlib/deflate it. The test re-encodes with `sips` for now.
- No API to forget per-MediaId GPU summaries: on `project_open` the app clears `Window.media`
  directly (`@hasField` guard), and GPU summary slices are never reclaimed (`next_slice` only
  grows). A `Window.resetMedia()` that also rewinds the slice allocator would fix both.
- `ui.Key` has no letters beyond v/z/t/l; MCP `ui_key` answers `UnknownKey` for others.
- `render_offline`, save and open block the UI thread (WS-C note 4); no progress.
- Old MediaStores after `project_open` are freed only at exit (memory grows per open).
- Recording latency compensation, real-mic test, device loss: see WS-A gaps.
- `--project` with a non-existent folder starts a new project there; no "new project" tool yet.
- The default session folder in `$TMPDIR` is not cleaned up.
