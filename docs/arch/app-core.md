# App core (`src/appcore`)

The desktop app (`src/app`) and the browser build (`src/web`) are two shells around one
**app core**. The core is the glue between the UI (`ui.Request` in, `ui.Status` out) and the
model and engine, wherever that glue does not depend on the platform. Before the core existed,
the web entry point copied this glue from `App`. A new request variant then compiled on the
desktop and broke the web build later. Now `Core.handle` is the only switch over `ui.Request`,
and it is exhaustive: a new variant fails to compile there, once, for both shells.

## What lives where

| | `src/appcore` (shared) | `src/app` (desktop shell) | `src/web` (browser shell) |
|---|---|---|---|
| Requests | `Core.handle`: every `ui.Request` | `App.applyUiRequest` → `core.handle` | `frame()` → `core.handle` |
| Status | `Core.status`: meters + session state, live params, modulators, GR, reverb, analysis, auto-record | the status line (+ collab summary) | the status line |
| Edits | `Core.edit`: automation-record, then `Host.apply` | collab-aware `applyEdit` / `applyGrouped` / `historyStep` | `History.do`, `Core.localHistoryStep` |
| Transport | play/stop/locate/toggles, loop (`setLoop`) | `Host.record` = engine record; MCP `transport` wrapper | `Host.record` = arm check + connect the mic |
| Takes | audio/MIDI takes, loop takes, slot takes (`poll`) | `Host.takeMedia` shares the take by hash with peers | no-op |
| Session view (D75) | `appcore/session.zig` | MCP adapter `session_ctl.zig` | — |
| Automation recording (M3) | `appcore/autorec.zig`, `Core.paramTouch/autoRecord` | plugin-editor touches → `paramTouch` | — |
| EQ v2 controller | `appcore/eq_ctl.zig` (`core.eqc`) | — | — |
| Groups / returns, MIDI import | `groupTrack`, `addReturn`, `importMidi` | — | — |
| Param names / value text | `Core.paramInfo` (built-ins) | `Host.plugin*` (hosted plug-ins) | `null` |
| Audio I/O | — | CoreAudio device | AudioWorklet (`web_audio_process`) |
| Files | — | real FS, panels, .als/.aaf/.zip, decode | MemFs + IndexedDB autosave, page downloads |
| ⌘K | — | `palette.zig` (sounds, plug-ins, MCP actions) | web palette (actions, devices, looks) |
| Plugins, MCP, collab | — | yes | "desktop-only" answers |

## The `Host` interface

`appcore.Host` is `{ ctx, vt: *const VTable }`. The shell owns the project, the history, the
media store and the engine, and gives `Core.init` pointers to them plus its `Host`. Every
`VTable` field must be set, so a hook that one shell forgets is a compile error in that shell.

| Hook | Desktop | Web |
|---|---|---|
| `apply(cmd, coalesce)` | `App.applyEdit` (shared-session ops, drag streaming) | `History.do` |
| `applyGrouped(cmd, group, sync)` | `App.applyGrouped` | `History.do` (+ publish if `sync`) |
| `history(redo)` | `App.historyStep` (per-user undo in a session) | `Core.localHistoryStep` |
| `publish(force)` | `forcePublish` / `syncEngine` | `publish` |
| `say(sev, msg)`, `now()` | status line, awake clock | status line, `performance.now` |
| `takeMedia`, `takeError` | `shareMedia` in a session; `take_errors` | no-op; `take_errors` |
| `pluginDesc/Text/Value` | the hosted instance | `null` |
| `import(paths, track, at)` | `App.importAt` | `importAt` (MemFs) |
| `paletteRun(section, key, track, at)` | `Palette.run` | `palRun` |
| `preview(key?)` | sound previews | message |
| `plugin(req)` | panels, docked editors, plugin params | message |
| `collab(req)` | share / join / leave | message |
| `copyText`, `look(id?)`, `record()` | window clipboard / theme; engine record | page clipboard / theme store; arm check, mic |

## Adding a `ui.Request` variant

1. Add it to `ui.types.Request`.
2. Handle it in `Core.handle` (`src/appcore/core.zig`). If the work does not depend on the
   platform, write it there. If only a platform can do it, add a `Host.VTable` hook (or route
   it through an existing one, as `plugin` and `collab` do), then implement the hook in
   `src/app/app.zig` (`host_vt`) and `src/web/main.zig` (`web_vt`).
3. Build both shells: `zig build` and `zig build web` (`zig build test` runs the web smoke test).

## Not shared (yet)

* **⌘K palettes.** The sections are built from platform sources (online sounds, plug-in
  catalogues and MCP actions on the desktop; a fixed action list on the web), so each shell keeps
  its own behind `Host.paletteRun`. A shared provider over a list of "action sources" is the
  next step if the two lists keep growing together.
* **Project install / open / save.** The steps are the same (stop, swap the media store, reset
  history, reset the core's loop, republish), but they use different file systems and media
  lifetimes (the desktop retires stores through the collab layer). Neither shell resets the
  Session-view state (`core.sess`) on open, as before the split; a shared `projectReplaced`
  that also does that is a small follow-up.
* **MIDI input.** CoreMIDI vs Web MIDI feed the same engine ring from each shell.

## Build

`src/appcore/build_part.zig` makes `c.appcore` (imports `core`, `dsp`, `io`, `engine`, `ui`)
and `test-appcore`. The web build makes its own copy against the wasm modules through
`build_part.module(…, libc = false, …)`.
