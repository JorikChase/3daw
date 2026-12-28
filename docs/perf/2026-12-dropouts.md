# Audio dropouts on a big song: December 2026

Branch `claude/dropouts`. One evening the log counted 28 dropouts in about four minutes: 17 tracks,
48 kHz, a buffer of 128 samples (2.67 ms per block).

## Causes

1. **macOS had moved the song's audio out of memory.** All audio is ordinary memory. When the Mac
   is short of it (8 GB, 9–12 GB swapped out), macOS compresses or swaps out what was not read for a
   while: also audio a few seconds ahead of the playhead. The audio thread then waits, in the
   middle of a read, until the page is back. A high thread priority does not help against that.
   A probe outside 3DAW (one realtime thread, waking every 2.67 ms, 220 s) showed it alone:

   | memory | reads over 1 ms | worst read |
   |---|---|---|
   | ordinary | 189 | 16.0 ms |
   | locked (`mlock`) | 0 | under 1 ms |

2. **Clips that start on the same bar did all their preparation in one block.** A stretched clip
   needs up to nine FFT frames before its first sample. With 12 such clips on one bar that was
   108 frames, about 6 ms, in a block of 2.67 ms: a sure dropout at every such bar, also on an idle
   Mac. Stretched tracks also ran one after another instead of in parallel.

3. **Each dropout was counted twice**, once as the device's overload and once as the jump in its
   clock: 28 in the log were about 14.

What set off the memory stalls came from outside: over 11 and 44 hours the logged dropouts lie on an
exact 10-second grid, with different songs, and nothing in 3DAW runs every 10 seconds. They also come
in bursts while programs are being built on the same Mac.

## What changed

- **`engine/keep.zig`**: a helper thread locks the audio from the playhead to 6 s ahead, the start of
  the loop and the start of every session clip, and lets go of what has been played. At most a
  32nd of the Mac's memory (8 GB: 256 MB). The renderer's own buffers stay locked. The audio thread
  never waits for it.
- **Stretched clips get ready early** (`Renderer.primeVoices`): during the 2 s before they start, about
  one FFT frame per 128 samples; also for the next loop pass, for queued session clips, and under the
  playhead while stopped. The sound is the same to the bit.
- **Stretched tracks run in parallel**: their voices are given out before the tracks start.
- **Counting**: one dropout counts once, and the log says what the slowest block took, or that macOS
  started a block late.
- **Offer**: after four dropouts within a minute a small card offers the next larger buffer, one
  click away ("Not now": not again at this buffer until the next start). Up to 1024 samples; not
  while recording.

## Numbers

`zig build bench -- --dropouts --seconds 25`: 17 tracks with 30 s of audio each, 12 of them stretched
in 8-beat clips, EQ and compressor on every track, six shapers, a reverb and a delay. A realtime thread
asks for a block every 2.67 ms, without a device and without sound. Rounds with and without locked
memory take turns, 25 s each (9,375 blocks). "Missed" = blocks not ready in time.

| run (two rounds each) | load | missed, ordinary memory | missed, locked memory | 99.9 % of blocks under: ordinary | locked |
|---|---|---|---|---|---|
| 1: before the early preparation | 14–25 | 69 and 21 | 7 and 7 | 6.2 and 3.9 ms | 1.4 and 1.2 ms |
| 2: with it, busiest Mac | 33–49 | 237 and 396 | 2 and 45 | 12.1 and 28.4 ms | 0.5 and 2.1 ms |
| 3: with it, calmer Mac | 13–29 | 1 and 11 | 0 and 3 | 0.8 and 2.3 ms | 0.6 and 2.4 ms |

- Run 1: with locked memory every miss was a bar where stretched clips start (5.7–6.5 ms, no page
  faults) or the first block. With the early preparation (runs 2 and 3) those bars no longer show up
  among the worst blocks.
- Run 2: of the 45, macOS started 38 more than 1 ms late.
- The Mac slept and woke during runs 2 and 3. That shows as single gaps of about 1.6 s, in rounds of
  both kinds; they are counted as misses above.
- An intermediate version, which prepared twice as much per block, is left out.
- Run back to back on one thread, the song costs 0.44–0.61 ms per block on average: the average was
  never the problem.

The Mac was busy with other builds all the time, so single numbers vary a lot; compare within a run.

## Not covered

- Samples of the sampler, the synth's tables, and memory inside plug-ins are not locked.
- Locking works on macOS only; elsewhere everything runs as before.
- A Mac too busy to start the audio thread on time still drops out. The log then says so, and a
  larger buffer helps.

## Tests that would catch it again

- `many stretched clips on one bar …` (engine): the worst block does 12 FFT frames instead of 108 (limit 26),
  the same output from the song's start, from right before the clips, and on worker threads.
- `song audio ahead of the playhead is locked …` (engine): how much is locked, before and after playing.
- `four dropouts in a minute …`, `the log tells a slow block …` (app), `dropouts: the card …` (ui).
