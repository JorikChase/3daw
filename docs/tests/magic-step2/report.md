# 3MAGIC sound pipeline (D110), step 2: user test + A/B

Run 2026-12-10 on branch `claude/magic-step2` (base 27a2711).

- **App:** `HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan`, windowed with no audio device. The transport runs on `engine_advance`.
- **Script:** `scripts/usertest_magic_step2.py`.
- **Outputs:**
  - `results.json`: every check, plus the raw data.
  - `shots/`: one per step.
  - `audio/`: 16-bit stereo copies of the renders.
  - `cauldron-patch.zon`: the patch saved by the test.

**37 / 37 checks passed.** No new `3daw-*.ips` crash reports.

## What was built

| Part | How it works |
|---|---|
| **Click a source tile** | A click on a source's channel tile drops one ball. It works with any tool except Waterway, Cable and Erase; with Waterway or Cable, a press-release without a drag does it. The ball is a note at the playhead in that source's **3MAGIC live** clip. The click also selects the source. |
| **MIDI keys** | New engine tap: note-ons from live input on an **armed** MIDI track are reported to the UI, recording or not (`Renderer.note_tap` → `Engine.drainNoteTap` → `Status.live_notes`). Selecting a source arms its track. Each key press becomes a ball at its song time. `magic key` plays a key through the same hardware-input path, for tests. |
| **Step editor** | A strip under the map, shown once there is a source. It has: <br>• the source chips S1…S6 (select / arm); <br>• **Play**, **Stop**, and **To start / Pause**; <br>• 16 step pads: a click toggles a pad, Shift-click makes an accent; <br>• a velocity lane under the pads: click or drag sets the velocity, and the top tenth is 127; <br>• the playing step, marked. <br>It edits the source's **3MAGIC pattern** clip: one bar, looping over the 4-bar clip. It reads the clip back every frame, so timeline edits show up in the pads. UI-tree ids: `magic.step.k`, `magic.vel.k`, `magic.src.i`, `magic.play`, `magic.stop`, `magic.return`. |
| **Stop** | **To start** (the default): stop returns the playhead, and every ball, to where play began. **Pause**: stop leaves both where they are. Either way, the balls are a pure function of the playhead. |
| **Vials** | MIDI transforms are applied in the order the ball passes them (`flow.expand`): <br>• **pitch** (semitones); <br>• **velocity** (dB on the note velocity); <br>• **chord**: major, minor, power, maj7, min7 or sus4; the chord tones split off at the vial and ride side by side; <br>• **arp**: notes per beat × steps, upward through the ball's chord, or root + octave for a single note; <br>• **delay**: interval × repeats, 0.6× velocity each; the **echo balls** leave the vial later. <br>Devices on the output track: <br>• **filter**: an EQ high-cut. It is created once a ball through the vial reaches that output, and bypassed when no ball passes. <br>• **reverb**: a send to a shared **3MAGIC Reverb** return, a reverb at 100 % wet. The send is removed when no ball passes the vial. <br>A split ball is a pure function of time like any other: `born` (where it split off) plus `dt` (time offset). |
| **Several outputs** | Up to 6 sources and 6 outputs per map. Each is its own track: `3MAGIC Source n` and `3MAGIC Out n`. A ball plays at the **first output it reaches**. Each output has its own instrument: Specimen, drums, or a sampler. A drum output loads the factory **Alien Kit** through a new `ui.Request.inst_preset`. |
| **Cauldron → ball** | `docs/magic/patch-contract.md` and `src/ui/magic/patch.zig`. One ZON document carries the instrument kind, an optional preset, instrument params by spec name, and an FX chain by spec name. The ingredients and brew are carried untouched. `parse` validates the document: format, version, known instrument and FX kinds, known param names. **Stub panel:** `brew()` turns ingredients into a deterministic patch. **Make ball** creates a source with the patch's colour and key, and an output whose track follows the patch every frame: instrument kind, preset, params, FX devices adopted or added, FX params and bypass. |
| **MCP** | New `magic` ops: `select`, `steps`, `key`, `transport`, `cauldron`, `patch` (load / `save:`), and `make_ball`. `source`, `output` and `vial` gained `off`, multiple instances and the new vial kinds. `state.pipeline` now lists `sources`, `outputs` (with instrument, patch, `arrivals_hash`, synced, eq and fx) and `cauldron` (with the patch ZON). |

## Pass / fail

| Step | Check | Result |
|---|---|---|
| build | waterway (2,1)→(15,1), source + output tracks, empty pattern = no balls | PASS ×2 |
| grid UI | clicking the source tile drops one ball, arriving at 2 + 4 beats (6.00) | PASS |
| grid UI | the click is a note in the 3MAGIC live clip | PASS |
| MIDI keys | selecting a source arms its track | PASS |
| MIDI keys | key 60 through the hardware-input path drops a ball at the key press (arrival key 60) | PASS |
| step editor | 5 pad clicks + 1 velocity-lane click write `X...x...x.x.x...` (127, 102 …) | PASS |
| step editor | one bar loops over the 4-bar clip: 20 balls | PASS |
| step editor | the UI tree shows checked pads and velocities | PASS |
| step editor | clicking an on pad turns it off (20 → 16) | PASS |
| transport | Play then Stop in the grid: the playhead and balls return to 0 | PASS |
| transport | To start / Pause toggles; in Pause, the balls stay exactly at `ballsAt(playhead)` | PASS ×2 |
| A/B | grid UI = MCP = timeline clip: same steps, same arrivals hash | PASS ×2 |
| A/B | same audio: 20 ms envelopes correlate 0.987 and 0.985; not bit-identical (see below) | PASS |
| vials | velocity −12 dB: velocities 127→32 and 102→26; RMS 0.0234 → 0.0136 | PASS |
| vials | delay ½ beat ×2: 20 → 60 arrivals (echo balls) | PASS |
| vials | chord, minor: each ball becomes 48-51-55 | PASS |
| vials | arp 1/16 ×4: 48 60 48 60, one per sixteenth | PASS |
| vials | chord then arp: C E G C′ | PASS |
| vials | reverb: a return track with a reverb, the output sends to it at −3 dB, the wet render is louder (RMS 0.0234 → 0.0379), and the send is removed with the vial | PASS ×3 |
| vials | filter 500 Hz: a real EQ, zero crossings 3017/s → 279/s | PASS |
| vials | pitch +12: arrivals at key 60 | PASS |
| cauldron | ember + frost + quartz brew a patch; saved as ZON, loaded back equal | PASS ×3 |
| cauldron | make ball: new source + `3MAGIC Out 2` = Specimen + saturator + reverb (from the patch) | PASS |
| outputs | three outputs: Specimen, cauldron patch, drum kit (16 pads, 8 zones) | PASS ×2 |
| outputs | each source reaches its own output; every arrivals clip is in step | PASS ×2 |
| outputs | 4-bar mix is non-silent (peak 0.584) and bit-identical twice | PASS |
| outputs | each output rendered alone is non-silent (peaks 0.199 / 0.309 / 0.425) | PASS |

Unit tests are in `zig build test-ui` (flow and patch) and `test-magic`:
- each vial kind and the pass order, including chord → arp;
- echo balls leaving the vial later;
- chord tones splitting at the vial;
- the first of several outputs;
- step text and velocity;
- the patch round trip, validation errors, a determinism check, and the drum brew.

## A/B: three ways to program the same pattern

The pattern `X...x...x.x.x...` (key 48), on the same source, chain and output:

| Path | Actions | Time | Steps | Arrivals |
|---|---|---|---|---|
| A — grid UI (pads + velocity lane, real `ui_click`s) | 6 | 0.23 s | `[127,0,0,0,102,0,0,0,102,0,102,0,102,0,0,0]` | 20, hash `f79c67db7cd1cf8f` |
| B — MCP (`magic steps name=…`) | 1 | 0.05 s | same | same hash |
| C — a normal MIDI clip on the timeline (`notes_add` into the pattern clip) | 1 | 0.04 s | same (read back from the clip) | same hash |

**Verdict:** the three paths produce **identical** notes.
- The grid UI costs one click per hit, plus one per accent. That is the drum-machine way, and it is quick enough by hand.
- MCP and the timeline cost one call each.

The renders are **not bit-identical**, and this is not a 3MAGIC bug.
- Specimen seeds each voice's noise and unison phases from the **note id** (`src/dsp/inst.zig:861`).
- Each path deletes and rewrites the notes, so the notes get new ids.
- The 20 ms envelopes match (correlation 0.987 and 0.985), but the sample-level difference is about as loud as the signal (+2.5 and +3.3 dB).
- Rendering the same project twice *is* bit-identical (the mix check).

To make the paths sample-identical, Specimen would need to seed from (tick, key) instead of the id. That is an engine decision, so it is left open.

## Findings

- **Hidden tile halves.** A raised tile in front covers the lower half of a lower tile behind it. In the demo map, the terrace at (2,2) covers (2,1). The UI tree's tile bounds still include that hidden part, so a click on the node centre hits the terrace. The test clicks the visible upper half. The tree bounds should be the visible part.
- **Missing glyphs.** ▶ ■ ↺ are not in the UI font, so the buttons drew blank. The buttons now use text: Play, Stop, To start / Pause.
- **Step grid JSON.** `std.json` writes `[16]u8` as a string, so the steps came out unreadable. They are now written as a number array.
- **No WebGPU in a fresh worktree.** A new worktree has no `src/ui/deps`, and the build quietly drops the window (`GpuUnavailable`, headless). The test used a symlink to the main checkout's deps. It is not committed.

## Open issues

- **Map persistence** (unchanged from step 1). Sources, outputs, vials and patches are view state. The tracks and clips persist with the project.
- **Per-ball devices.** Filter and reverb are per output track, so two sources reaching one output share them. The MIDI vials are per ball.
- **One patch per output.** An output plays its own patch. Two different patches arriving at one output play through the output's patch.
- **Computer keyboard.** There are still no computer-keyboard notes. MIDI keys, clicks and the step editor all work.
- **Make ball in the UI.** It is MCP-only for now. The real cauldron panel is expected to call `makeBall` and to write the ZON file.
- **Auto-arm.** Arming the selected source is done once per selection. Disarming by hand sticks until the selection changes.
