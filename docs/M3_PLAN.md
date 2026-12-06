# M3 build plan — plugin parameters, automation, modulation, panels

Started 2026-12-06. Decisions D51–D55; design in `docs/PLUGIN_PANELS.md`. Same rules as M1/M2: every edit
is a `core.Command`; workstreams own their dirs; commit nothing; the integrator verifies and commits.

## Done means
1. Any parameter — track gain/pan, EQ band fields, shaper depth/phase, any plugin parameter — can get an
   automation lane with points and bent segments; playback follows it sample-accurately (CLAP natively,
   VST3/AU through timed events, built-ins directly).
2. Modulators per track: LFO (shape engine, tempo-synced), random/S&H, envelope follower (any track),
   macro knob. Drag a modulator onto any knob → route with depth; the knob shows a live ring (D36: no
   animation, just the live value).
3. Turning a knob in a plugin's own editor is captured: it updates our panel, syncs to collaborators,
   and with automation record armed writes points (latch/touch).
4. ZON panels (D53) on our own layout kit (D55): load, hot-reload, resize; "Save as panel" from the
   generic grid; MCP `panel_get/set/suggest`; a shipped panel for Surge XT Effects.
5. Native editors dock into a 3DAW area (in-process) or float (sandboxed) (D54).
6. M2 gaps: direct-vs-relay + true RTT in the status line; libcollab validates incoming ops; plugin state
   syncs as a hashed blob; a plugin crash names only the plugin that crashed.
7. `zig build test` green; golden tests for automation and modulation on built-ins and on the CLAP
   test plugin; two-peer test with automation + routes converging.

## Core additions (done, integrator)
`ParamAddr{owner, param}` + `params` numbering for built-ins; per-track flat lists `auto_lanes`,
`auto_points` (parent: lane), `modulators`, `routes` (parent: modulator); 16 commands; deleting a
device/track purges lanes and routes aimed at it; `Track.deinitLists/cloneLists`.

## Workstreams
| WS | Owner | Scope |
|---|---|---|
| **M** collab | agent (WS-M) | schema + fuzz for the new lists; `conn_info` (direct/relay, RTT); validate incoming ops in libcollab; plugin state as a hashed blob |
| **P** plugin host | agent (WS-P) | capture param edits from native editors (all formats); shim ABI v3 timed param events; CLAP `PARAM_MOD`; per-thread crash marker; value↔text; `openEditorInView` for docking + resize |
| **E** engine/app/mcp | agent (WS-F) | MCP names for new commands; project file v3; automation + modulation evaluation and delivery; touch/latch recording; app wiring; panels MCP tools; golden tests |
| **D** UI | R4 session | after the D55 layout kit: automation lanes for any param, modulator strip, drag-to-route, rings, ZON panels on the kit, docked editor area |
