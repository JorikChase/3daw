# Tools as rows of blocks (D192, D198)

2026-12-28. How to use it and how it works: [docs/timeline-tools.md](../../timeline-tools.md).

## What was tested

- **User test**, `scripts/usertest_timeline_tools.py`: an offscreen app on a synthetic three-track
  song, driven with mouse and keyboard events. Checks and results: [results.md](results.md).
  It draws, moves, copies, splits and duplicates blocks, undoes, adds a point, types a value,
  edits over the audio, opens a track with seven tools, folds rows, uses clip tools on two clips,
  shrinks a track, and takes a picture in every look. For D198 it hovers and clicks sources, drags
  a slider, undoes, applies and saves presets, puts an LFO in a span, makes splines, drags a slope
  handle, copies a curve to the pitch tool, and calls `curve_edit`.
- **Sound in that test**: before the first block, the render with blocks on and the render with
  blocks off are the same samples. Inside the block they differ.
- **Old projects**, `scripts/usertest_timeline_compat.py`: the app from before this work makes and
  saves a project with all 10 modules, each as a track lane, a clip lane and a hosted module (30
  lanes). Both versions render that file. The difference is 0 on every sample (8 s, stereo).
- **Unit tests**: blocks and their commands (`src/core/blocks.zig`), playback edges
  (`src/dsp/placed.zig`), realtime against offline (`src/engine/tests.zig`), the project file, the
  shared-session schema and validator, and the rows (`src/ui/rows_test.zig`).
- **Splines sound as drawn**: a volume block with a spline, an S curve and an LFO is compared with
  the drawn curve sample by sample, realtime and offline (`src/engine/tests.zig`).

Results with `main` merged in: full suite 118 of 118 steps, 1254 of 1275 tests passed, 21 skipped,
none failed. User tests: rows 32 of 32, parameters 14 of 14, handle 11 of 11, waveform after the
tools 7 of 7.

One test outside this work failed now and then in earlier runs: "link engine: alone, Play starts at once…". It
compares with the real clock, off by 0.0024 to 0.0043 beats where 0.002 is allowed. In six
alternating runs each on a busy Mac, `main` failed once and this branch twice; that is too few to
say whether the two differ. This work does not change the Link code or that test.

## The waveform after the tools (step 3)

`scripts/usertest_timeline_heard.py` measures the drawn waveform of a steady tone: 7 of 7 checks.
A volume block closes it from full height to 13 %, bars outside the block keep their height, a
switched-off block brings the original back, a gate leaves gaps, and the button and `⌥O` switch it.
Engine tests compare a piece with the same bars of a whole-song render, and check that an edit
renders only the pieces it can change. Pictures: `heard/shots/`.

| 12 tracks with clips and a volume tool | mean work per frame |
|---|---|
| original waveforms | 2.9 ms |
| waveforms after the tools | 2.8 ms |
| the same while a curve is edited all the time | 3.2 ms |

## Rows for every parameter, and own settings (step 4)

`scripts/usertest_timeline_params.py`, results in `params/`. The last moved control is offered
first; a new block changes nothing in the sound until it is drawn; a typed -30 dB is heard inside
the block only; an LFO drives an EQ band; a block gets its own tool settings; a row opened low in a
17-track song scrolls into view with its curve bar and stays still when it already fits.

## The handle on the audio (step 5)

`scripts/usertest_timeline_handle.py`, results in `handle/`. A drag writes one block on exactly the
selected range, the sound matches the value shown, everything outside is sample-identical, and one
undo takes back the block and the tool it added. Pitch moves in semitones; time repeats give the
same samples again.

Found by the tests and by looking at the pictures, and fixed:

- The parameter list showed built-in devices without any parameters. This was also so in the older
  `+Lane` list, except for the Synth Station.
- EQ parameters did not say which band they belong to.
- The handle first sat inside the selection and took over dragging and right-clicking there. It now
  sits beside it.
- A block's last point was reported at the block's start, so the position beside the value was wrong
  and a click by name over MCP hit the first point.
- An emptied automation lane turned into a tool row by itself.

## Frame cost

A rough check, offscreen at 1600 x 1000 with the pointer moving: 30 tracks with 7 tools each. Mean
work per frame: 2.1 ms with the rows shown, 2.0 ms with one open, 6.8 ms with the rows hidden,
where the old curves are drawn over the audio. One run each, on a busy Mac. With rows shown, fewer tracks fit on the screen, so this does not say that rows cost
less per track.

## Screenshots

Pictures are in [shots/](shots/). The most useful: `typed-value`, `over-audio-edited`,
`many-rows`, `curve-lfo`, `curve-saved`, `curve-spline`, `curve-tangent`, `one-line`, `clip-tools`, `small-track`, and one `look-…` per look.

Found by looking at them, and fixed:

- In flat looks the open row's buttons had the header's colour, so they did not look like buttons.
- A track lane and a module in a Shaper device were both called "Volume". Device rows now say
  "Volume · Shaper".
- Folding a track's rows into one line brought the old curves back over the audio. The audio now
  stays clean; the old curves show only while all rows are hidden (`Shift+O`).
- On the silver buttons of the Alien Studio looks the curve bar's text and icons were too pale.
- In a narrow window the curve bar cut its words. It now uses short names there.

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

- **The curve bar sits under the open curve**, one line high; the presets add a tray only while
  `Presets` is on.
- **An LFO always writes its points too.** Playback, older apps and copying need nothing special,
  and moving a point simply makes it a drawn curve.
- **A source placed in part of a curve becomes ordinary points** once the selection changes.
- **`Simplify` allows 2 % difference**, so a sharp zigzag keeps all its points.
- **The waveform after the tools is on by default**, with the original as a thin outline on top.
- **It is a real render of the track** through the tools, not an estimate, so time, pitch and noise
  tools show too. EQ, compressors and plug-ins are left out.
- **Your own curves belong to you, not to the project** (`curves.zon` in the preferences folder).

- **Parameter rows are automation lanes underneath**, so there is one value for a parameter, not
  two that fight. In a block the block counts; outside it the breakpoints do.
- **A parameter gets a row when you choose it or it has blocks**, not for every automation lane.
- **The first block on a plug-in parameter also writes one breakpoint**, so the plug-in returns to
  its value after the block.
- **The handle leaves a tool alone that repeats through the whole song** and adds its own row.
- **Time on the handle means repeats (up) and slower (down)**, not a free curve.
- **With several tracks selected the handle works on the track where the selection began.**

## Not finished

- Rows for plug-in parameters are tested with the engine's rules and the interface, not with a real
  plug-in: none was loaded.
- A parameter row without blocks is not remembered when the project is opened again.
- The waveform after the tools does not show parameter rows (volume, EQ, compressor).
- The handle's volume tool only turns down. To go louder, choose the track's volume row.
- The waveform after the tools is not drawn in the web version, on frozen tracks or on take lanes.
  A curve driven by an envelope follower on another track is drawn at rest there.
- An older app in a shared session plays holds, steps and splines as straight or bent lines.
- A curve holds 32 points, so fast LFO cycles in a long span reach a limit.
- Saved curves can be used over MCP only through the UI tools; `curve_edit` has the built-in ones.
- Export to Ableton Live leaves timeline shaper lanes out, with or without blocks, as before.
- Blocks on parameters are not exported to Ableton Live either.
- The handle needs audio: it does not show on tracks with only MIDI.
