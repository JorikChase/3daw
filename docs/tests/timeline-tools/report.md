# Tools as rows of blocks (D192): steps 1 and 2

2026-12-28. How to use it and how it works: [docs/timeline-tools.md](../../timeline-tools.md).

## What was tested

- **User test**, `scripts/usertest_timeline_tools.py`: an offscreen app on a synthetic three-track
  song, driven with mouse and keyboard events. Checks and results: [results.md](results.md).
  It draws, moves, copies, splits and duplicates blocks, undoes, adds a point, types a value,
  edits over the audio, opens a track with seven tools, folds rows, uses clip tools on two clips,
  shrinks a track, and takes a picture in every look.
- **Sound in that test**: before the first block, the render with blocks on and the render with
  blocks off are the same samples. Inside the block they differ.
- **Old projects**, `scripts/usertest_timeline_compat.py`: the app from before this work makes and
  saves a project with all 10 modules, each as a track lane, a clip lane and a hosted module (30
  lanes). Both versions render that file. The difference is 0 on every sample (8 s, stereo).
- **Unit tests**: blocks and their commands (`src/core/blocks.zig`), playback edges
  (`src/dsp/placed.zig`), realtime against offline (`src/engine/tests.zig`), the project file, the
  shared-session schema and validator, and the rows (`src/ui/rows_test.zig`).

Results on the final code with `main` merged in: full suite 112 of 112 steps, 1180 of 1200 tests
passed, 20 skipped, none failed. User test 19 of 19.

## Frame cost

A rough check, offscreen at 1600 x 1000 with the pointer moving: 30 tracks with 7 tools each. Mean
work per frame: 2.2 ms with the rows shown, 2.5 ms with one open, 6.4 ms with the rows hidden,
where the old curves are drawn over the audio. One run each while other builds were running. With
rows shown, fewer tracks fit on the screen, so this does not say that rows cost less per track.

## Screenshots

Pictures are in [shots/](shots/). The most useful: `typed-value`, `over-audio-edited`,
`many-rows`, `one-line`, `clip-tools`, `small-track`, and one `look-…` per look.

Found by looking at them, and fixed:

- In flat looks the open row's buttons had the header's colour, so they did not look like buttons.
- A track lane and a module in a Shaper device were both called "Volume". Device rows now say
  "Volume · Shaper".
- Folding a track's rows into one line brought the old curves back over the audio. The audio now
  stays clean; the old curves show only while all rows are hidden (`Shift+O`).

## Choices I made

- **The first block takes the tool's curve, and the tool's own curve goes flat.** An older app in
  a shared session then plays the tool as doing nothing instead of playing the wrong curve.
- **A block that is switched off still covers its place**: the tool rests there.
- **Blocks on a clip tool count from the clip's start**, so they move with the clip. When the left
  edge of the clip is trimmed they stay on the same audio.
- **A block dragged over another cuts it only where it is dropped**, not along the way.
- **Fades of 5 ms at block edges lie inside the block**, so nothing outside changes.
- **A tool with blocks ignores its curve input** (an LFO or a sidechain driving the curve).
- **Copying, splitting, reversing and pasting clips now also carries their pinned tools.**
- **Rows show by default** on every track that has tools.
- **Clip tools of one kind share a row**, each drawn inside its own clip.
- **`O` is the key** for the curve over the audio; it was free in the arrangement.

## Not finished

- Steps 3 to 5: the waveform as it sounds after the tools, rows for EQ, compressor and plug-ins,
  and the handle on the audio.
- D198 was added while this was being built: picking LFOs, presets and splines inside the open
  row. The row does not offer that yet; the device panel's `CURVE` menu does.
- A block's own module settings (`own`) exist in the data and over MCP, but the row has no
  control for them.
- Export to Ableton Live leaves timeline shaper lanes out, with or without blocks, as before.
