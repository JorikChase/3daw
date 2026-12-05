# APP — headless 3DAW app (M1, integrator)

Status 2026-12-05: headless app + MCP server working; `zig build test` green (75 pass, 1 skipped
opt-in device test); `zig build` green. Window (WS-D) not wired yet. Nothing committed.

## Files

| File | What |
|---|---|
| `src/app/app.zig` | `App`: owns `core.Project`, `core.History`, `io.MediaStore`, `engine.Engine`, project folder. Implements every `mcp.Host` method (`mcp.Host.of(App, app)`). `frame(&mailbox)` = one UI-thread frame without a window. |
| `src/app/main.zig` | `3daw` entry: headless 120 Hz loop, MCP server, discovery file, SIGINT/SIGTERM shutdown; `3daw mcp` stdio bridge. `uiFrame()` is the seam for `ui.Window.frame()`. |
| `src/app/build_part.zig` | `app` module, `3daw` exe, `run`, `test-app` (also part of `test`). Does not import `ui` yet. |
| `tests/app/flow.zig` | End-to-end: real App + real MCP server (ephemeral port) + HTTP client; recorded-take test. |

## How to run

```
zig build                                   # zig-out/bin/3daw
zig-out/bin/3daw                            # new session in $TMPDIR/3daw/session-<pid>/Untitled.3daw
zig-out/bin/3daw --project ~/Music/Song.3daw   # opens it if project.json exists, else new project there
zig-out/bin/3daw --port 7481 --no-audio     # other port; offline-only engine
zig-out/bin/3daw mcp [--url http://127.0.0.1:7480/mcp]   # stdio bridge (finds a running instance)
zig build test-app                          # app end-to-end tests
```

On start it prints the project folder and the MCP URL. If the audio device fails to open, it says
so and continues offline-only (all edits and `render_offline` still work). Ctrl-C stops it cleanly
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
- **ui_\***: `Unsupported` in headless mode.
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

Real binary checked: started with the device, `tools/list` and `project_get` via curl, SIGINT →
clean exit, discovery file removed. Nothing was played.

## Gaps

- No window: `uiFrame` is a no-op until WS-D's `ui.Window` is wired (then also `uiTree`, `click`,
  `key`, `screenshot`).
- `render_offline`, save and open block the UI thread (WS-C note 4); no progress.
- Old MediaStores after `project_open` are freed only at exit (memory grows per open).
- Recording latency compensation, real-mic test, device loss: see WS-A gaps.
- `--project` with a non-existent folder starts a new project there; no "new project" tool yet.
- The default session folder in `$TMPDIR` is not cleaned up.
