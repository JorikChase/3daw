# M2 build plan

**Goal:** M1 plus plugins, two-machine live co-editing, shaper lanes + device, `.als` import,
⌘K with royalty-free sounds, and the M1 gaps closed. Started 2026-12-05. Same rules as M1
(`docs/M1_PLAN.md`): every edit is a `core.Command`; each workstream owns its files; commit nothing;
the integrator wires and commits.

## Done means
1. **Plugins (R5, D8, D11, D41, D42, D46):** scan VST3/AU/CLAP in a child process; insert a plugin on
   any track (UI, ⌘K, MCP); it processes in the engine with PDC; state saved with the project; a
   crashing plugin moves itself out of process. Native editor opens in its own window.
2. **Co-editing (R6, D14, D15, D37, D38):** "Share" gives a link; a second 3DAW (same Mac or another)
   joins with it; both edit at once and converge; presence cursors and selections show; media syncs
   by hash; per-user undo. Development uses n0's public relays (A11).
3. **Shaper (R7, D17):** shaper device in the chain and shaper lanes on tracks/clips (volume, pan,
   filter, time-remap), tempo-synced, drawn and edited in the timeline.
4. **`.als` import (R10, D20):** open a Live set → tracks, audio clips, tempo, mixer; a report lists
   what was skipped (devices, MIDI, warping beyond straight).
5. **⌘K + sounds (R11, D32–D34):** ⌘K finds actions, devices, plugins, tracks and sounds (Openverse;
   Freesound once a client id exists, A12); preview; drag/⏎ to import; licence + credits file on export.
6. **M1 gaps:** clip fades, EQ parameter smoothing, render/save/open off the UI thread, project file
   stores every M2 field, `ui_click` scrolls into view, MCP drag tool.
7. `zig build test` green; e2e: two app instances co-edit over iroh and converge; a song with a plugin,
   a shaper lane and fades renders and null-tests; a real `.als` imports and renders.

## Core additions (done, integrator, 2026-12-05)
`Clip.fade_in/fade_out/fade_shape`, `Shape` (32-point curve, target, rate, depth, phase),
`Device.shape` (kind `.shaper`), `Lane` (shaper lane, track- or clip-pinned), `Device.plugin`
(`PluginRef`: format, uid, name, state_path, sandbox). Commands: `set_clip_fades`, `add_plugin`,
`set_plugin_state`, `set_plugin_sandbox`, `set_shape`, `add_shaper_lane`, `set_lane_on`,
`remove_lane`. Engine passes `.shaper`/`.plugin` through until phase B.

## Phase A — in parallel

| WS | Owner | Owns | Delivers |
|---|---|---|---|
| **P** plugins | agent | `src/plugins/` | R5 port: JUCE 9 headless C shim (VST3/AU) + native Zig CLAP host; child-process scanner; sandbox host (shared memory); `Instance{process, latency, getState/setState, params, openEditor}`; offline tests with installed plugins (skip if absent) |
| **M** collab | agent | `src/collab/` (Rust `libcollab` + Zig binding) | R6 port: Loro doc schema for the whole `core.Project`, `Command → ops`, remote ops → `Project`, per-user undo, presence, iroh transport, blobs by BLAKE3, ticket join; tests: two peers converge in-process and across processes |
| **S** shaper DSP | agent | `src/dsp/shaper.zig`, `src/dsp/fade.zig`, `src/dsp/smooth.zig` | R7 port: evaluate `core.Shape` at a tick, the four targets incl. time-remap ring buffer; fade curves; parameter smoothing helpers; golden tests |
| **X** `.als` | agent | `src/io/als.zig`, `src/io/testdata/` | Zig port of R10's reader → `core.Project` + import report; copies referenced audio into `media/` |
| **K** sounds | agent | `src/sounds/` | R11 port: source interface, Openverse + Freesound (OAuth PKCE, no secret), search, preview cache, licence record, credits file, MCP-ready API; network tests opt-in |
| **D** UI | R4 session | `src/ui/` | ⌘K overlay, shaper lane + device editors, fade handles, plugin device panel (params + open editor), presence cursors/selections, share/join dialog, drag-to-import from ⌘K |
| **F** M1 gaps | agent | `src/engine/` (except shaper/plugin processing), `src/io/project_file.zig`, `src/app/`, `src/mcp/` | fades + EQ smoothing in the engine (using S's helpers when ready, else local), async render/save/open, save/load all M2 fields, `ui_click` scroll-into-view, `ui_drag` tool |

New files' `root.zig` exports are added by the module's current owner on request.

## Phase B — integrator, after A
Engine: shaper device + lanes, plugin instances with PDC. App: collab session (Loro replaces
`core.History` while shared), sounds provider for ⌘K, `.als` open, plugin scanning at start. MCP:
plugin, sound, share/join tools. End-to-end tests from "Done means" 7, then screenshots and a run
command for Jorik.

## Assumed (logged in DECISIONS.md)
A11 Development builds use n0's public iroh relays (R6: allowed for development); our own relays are
an outward-facing step that needs Jorik's go.
A12 Freesound uses OAuth2 + PKCE with a public client id and no secret (R11). Registering the app
with Freesound is Jorik's step; until then ⌘K searches Openverse only.
