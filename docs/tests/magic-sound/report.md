# 3MAGIC sound pipeline (D110), first playable step: user test + A/B

Run 2026-12-10 on branch `claude/magic-sound-b3a8ee` (base d1b63fe), with
`HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan` (windowed, no audio device; the
transport is driven with `engine_advance`). Script: `scripts/usertest_magic_sound.py`.
Outputs: `results.json` (every check plus the raw data), `shots/` (one per step), `audio/`.

**24 / 24 checks passed.** No new `3daw-*.ips` crash reports.

## What was built

| Part | How it works |
|---|---|
| Pattern source | `magic source` on a channel tile creates the **3MAGIC Source** MIDI track (it has no instrument) and a 4-bar **3MAGIC pattern** clip with a 1-bar loop. Steps are written in sixteenths (`X...x...x.x.x...`). Each note on the timeline emits one ball. |
| Click / live notes | `magic click` writes one note at the playhead into the **3MAGIC live** clip, so one ball drops at that moment. Live MIDI goes through ordinary recording on the armed source track. |
| Waterway = musical delay | A trace runs one ball from the source using the existing roll rules: slopes, lifts, roll-back and dams. It steps in fixed 1/192-beat increments, so travel time is in **beats**. Travel can be beat-snapped (`magic flow name=beat`). In that case the ball is stretched in time so it reaches the output exactly on the snapped beat. |
| Ball position | `ballsAt(t)` is a pure function of song time. Stop, locate and loops only change `t`. Stop returns the playhead to where play began, like Live's start marker. |
| Vial = real device | **pitch**: transposes the notes of every ball that passes it (MIDI transpose). **filter**: a real EQ high-cut band on the output track; the EQ is bypassed when the balls do not pass the vial. |
| Output = real track | **3MAGIC Out** is an ordinary MIDI track with a stub patch: Specimen by default, or drums / sampler. The arrivals (emit + travel, transposed) are written to an ordinary **3MAGIC arrivals** MIDI clip, so the mixer, recording and renders treat them like any other notes. |
| Timeline sync | Each frame, the arrivals are recomputed from the source clips on the timeline. When they differ, the arrivals clip is rewritten. Timeline edits move the grid's balls. |
| MCP | `magic` ops: `source`, `output`, `vial`, `flow`, `click`, `balls` (positions at song time n beats), `mode`. The `state` op adds `pipeline`: travel, vials, arrivals, synced, and the ball positions at the playhead. |

## Pass / fail

| Step | Check | Result |
|---|---|---|
| build | waterway (2,1)→(15,1) routed (14 channels) | PASS |
| build | source track + looping pattern clip (5 hits × 4 laps = 20 balls) | PASS |
| build | output track created, 20 arrivals synced | PASS |
| build | travel = path / speed: 7.224 beats for 13.5 tiles | PASS |
| build | pitch vial +7: arrivals 48 → 55 | PASS |
| build | filter vial = a real EQ on the output track, passed by the balls | PASS |
| build | output track has Specimen + the vial EQ (mixer track) | PASS |
| play | balls on the map while playing (1 → 10) | PASS |
| play | silent until the first ball arrives (7.2 beats), then the instrument plays | PASS |
| stop | stop returns to where play began (12.0 → 0.0 beats) | PASS |
| stop | …and the balls with it (only the beat-0 ball, on the source tile) | PASS |
| locate | locating to 9.25 beats twice, via another position, matches `ballsAt(9.25)` exactly | PASS |
| loop | loop 0–2 bars wraps; balls follow the playhead back | PASS |
| timeline | the emitter's pattern is a normal MIDI clip in the arrangement | PASS |
| timeline | removing a note on the timeline loses one ball per lap (20 → 16) and rewrites the arrivals | PASS |
| timeline | moving a note to C4 on the timeline: its arrival becomes 67 (+7 vial) | PASS |
| render | 4-bar render is non-silent (peak 0.162) | PASS |
| render | two renders are bit-identical (3 072 000 bytes) | PASS |
| A/B | A, free-running: same song time twice gives different balls | PASS (A is wrong, as expected) |
| A/B | B, time-locked: same song time twice gives identical balls | PASS |
| A/B snap | travel off: first note at its arrival, 8.224 beats (measured 8.2247) | PASS |
| A/B snap | travel beat: first note at 9.000 beats (measured 9.0003) | PASS |
| A/B snap | snap puts arrivals on the beat grid; unsnapped does not | PASS |
| click | click drops one ball at the playhead (16 → 17) | PASS |

Unit tests (`zig build test-magic`, plus the flow tests in `test-ui`):
- ball position at time t, before and after a locate and a loop;
- note-on = emit + travel, including the beat snap and the speed;
- a pitch vial transposes, a vial off the path does not, and a dam loses the ball;
- slopes and lifts as functions of time, with a deterministic trace;
- looping clip expansion;
- the 4-bar engine render is non-silent, bit-identical twice, and its first sample lands exactly on beat 6;
- a +12 vial halves the rendered period (738 → 368 samples).

## A/B verdicts

1. **Free-running balls (A, main) vs time-locked balls (B): B wins.**
   - **Locate and loop:** in A, locating to beat 4 twice gave different balls: one ball at x 3.53, then two balls at x 7.76 and 6.06. A's balls run on wall-clock time and ignore the transport. In B, every locate and loop wrap put every ball exactly where `ballsAt(song time)` says.
   - **Determinism:** A cannot be rendered at all. In main the balls have no sound path, so there is nothing to compare between two renders. B's two 4-bar renders are bit-identical.
2. **Travel delay unsnapped vs beat-snapped: both are exact, and they sound different.**
   - Unsnapped, the raw 7.224-beat travel lands the notes 0.224 beats off the grid (first note at 8.2247 beats). That is a swung, off-grid echo of the pattern.
   - Beat-snapped, the travel becomes 8 beats, and every note lands on the pattern's own grid (first note at 9.0003 beats).
   - Compare `audio/travel-off.wav` with `audio/travel-beat.wav`. For a drum pattern, snap is the musical default. Unsnapped is the "liquid" feel.

## Findings

- **Stop did not return to the start.** The transport's stop leaves the playhead where it is. D110 asks that stop return to the start, so the 3MAGIC pipeline now locates back to where play began, like Live. This only happens while a pipeline is configured. A global setting for it is open.
- **Requests made from inside an MCP call were dropped.** The view clears requests at the start of each frame, so edits issued from inside an MCP `magic` call between frames were lost. Pattern notes went missing in one run. Fixed: the pipeline issues edits only from the per-frame tick; MCP calls only compute.
- Track meters stay at −150 dB under `engine_advance` (no audio device), so "hear notes" is measured with `instrument_readout` (the Specimen level).
- Transport requests reach the engine on its next cycle. Without an audio device, tests must call `engine_advance` after a locate or stop.

## Open issues

- **Per-ball filtering:** a filter vial is one EQ on the output track. It is exact for a single path. If channels branch, each branch will need its own output track, or the filter needs to become a per-note parameter.
- **Undo:** arrivals regeneration is an undo step (merged per burst). Undoing it makes the sync rewrite the arrivals. The arrivals clip should probably be outside undo, or marked as derived.
- **Map persistence:** the map, source, output and vials are view state, not in the project. Reopening the project keeps the tracks and clips, but not the grid wiring.
- **Computer keyboard:** computer-keyboard notes over the grid are not wired. Clicks and recorded live MIDI work.
- **Stub patch:** the patch is a plain Specimen preset until the cauldron panel's ZON patch lands.
- **Pre-existing golden drift:** the 3MAGIC responsive goldens had drifted on main (a `transport.layouts` button), so they were regenerated.
