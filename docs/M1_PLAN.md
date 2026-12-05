# M1 build plan

**Goal (D21, D45):** one 3DAW app on macOS that records and plays audio clips on an arrangement
timeline, with a zero-latency EQ on any track, and every action drivable over MCP. Built from the
proven R3 / R4 / R7 / R8 experiments. Started 2026-12-05.

## Done means
1. `zig build run` opens the 3DAW window (Dawn/WebGPU, tokens v0.3.1): transport bar, arrangement
   with track headers, clips with D49 view modes, a device panel showing the selected track's EQ.
2. Play, stop, locate, loop; tempo; record-arm a track and record from the input into a new clip;
   import WAV by drag-drop or MCP; move, trim, delete clips; gain/pan/mute/solo per track.
3. EQ (R7, zero-latency mode, 8 bands in the M1 UI) on any track; its curve drawn in the panel.
4. Save/open a project folder (`name.3daw/project.json` + `media/`); undo/redo for every edit.
5. MCP server (localhost, no token, D43) exposes every command, the UI tree, click, screenshot,
   render-offline. An automated MCP test builds a song, renders it, and null-tests it.
6. Tests green: `zig build test` (unit + golden audio), `zig build test-mcp` (end-to-end UI flow),
   `zig build bench` (120 Hz on 200 tracks holds).

Not in M1: plugins (M2), multiplayer/Loro (M2), session view, piano roll/MIDI, shaper, ⌘K,
Blender-style area splitting (M1 has the fixed default workspace), Windows.

## Architecture (threads)

```
 OS input ─┐                       ┌──────────── MCP I/O thread (src/mcp)
           ▼                       ▼  jobs via mailbox (R8)
      UI thread (src/ui + src/app) — owns core.Project, applies core.Command,
           │                        keeps undo history, compiles engine.Graph
           │ publish Graph (rt.Slot) + param events (rt.Spsc)
           ▼
      Audio thread (src/engine) — CoreAudio IOProc, never allocates/locks (R3)
           │ meters, playhead, recorded blocks (rt.Spsc)
           ▼
      Disk thread (src/engine/record) — writes recorded audio to media/
```

Every edit, from mouse or MCP, is one `core.Command` applied on the UI thread. That single path is
what makes MCP tests exercise the real app, and it is the seam where Loro (D38) replaces
`core.History` in M2.

## Source layout and owners

| Dir | Owner | What |
|---|---|---|
| `src/core/` | integrator (this session) | project model, commands, undo, time, ids, realtime queues. **Frozen interface**: change only by request |
| `src/engine/` | WS-A | CoreAudio I/O (R3), graph compile from `core.Project`, transport, clip playback with SRC, recording, meters, offline render |
| `src/dsp/` | WS-B | EQ (R7) zero-latency, gain/pan law, meters math, golden-audio tests |
| `src/io/` | WS-B | WAV read/write, project save/load, waveform + spectral summaries (D49) |
| `src/mcp/` | WS-C | MCP server (R8) + tool catalogue mapped 1:1 onto `core.Command`, UI tree, click, screenshot, render |
| `src/ui/` | WS-D (R4 session) | Dawn window, widgets, arrangement, transport, track headers, device panel, D49 modes, hit-testing, tree for MCP |
| `src/app/` | integrator | `main.zig`: wires threads, mailbox, graph publishing, file dialogs |
| `tests/` | each WS adds its own; integrator owns `tests/mcp_flow` | |

Rules for workstreams: work only in your directory (plus `docs/m1/WS-<x>.md` for notes), commit
nothing, keep `zig build test-<module>` green, never touch the audio thread rules from R3
(no alloc, no locks, no syscalls). If you need a change in `src/core`, write it in your notes and
message the integrator.

## Order

1. **Integrator:** `build.zig`, `src/core` with tests, stubs for every module so `zig build` passes.  ← now
2. **In parallel:** WS-A engine, WS-B dsp+io, WS-C mcp, WS-D ui (after R4 finishes D49).
3. **Integrator:** `src/app/main.zig`, end-to-end MCP flow test, bench, fix seams.
4. Jorik tests recording with a real microphone (Claude-run processes have no mic access).

## Interfaces each workstream must provide

- `engine.Engine`: `create(gpa, cfg)`, `start()`, `stop()`, `publish(project: *const core.Project, media: *const io.MediaStore)`,
  `transport(cmd: TransportCmd)`, `snapshot() Status` (playhead tick, playing, recording, meters per track),
  `renderOffline(project, media, range, out_path)`, `drainRecorded()` → new media + clip proposals.
- `dsp.Eq`: R7 API (`init`, `setBand`, `process`, `responseDb`), plus `dsp.panGain(pan) [2]f32`.
- `io`: `wav.read/write`, `MediaStore` (id → samples, summaries), `project_file.save/load`,
  `summary.build(samples) Summary` with peak/RMS/centroid/3-band/log-spectrum per slice and mip levels.
- `mcp.Server`: `start(port, *Mailbox)`; tool list generated from `core.Command` fields + UI tools.
- `ui.Window`: `create(tokens)`, `frame(project, status) []core.Command` (UI emits commands, never edits the model), `tree()` for MCP, `inject(event)`, `screenshot()`.
