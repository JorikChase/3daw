# Tools as rows of blocks on the timeline (D192)

A shaper curve no longer has to repeat through the whole song. Each tool of a track has a row
under the track, and in that row you place **blocks**: this curve here, another curve there,
nothing in between.

## Using it

### Rows

- Every tool on a track gets a slim ribbon in its own colour under the track: clip tools first
  (drawn inside their clips), then track lanes, then the shaper devices and the modules inside
  them. That is the order the sound passes through them.
- Click a ribbon or its name to open it. One row is open at a time.
  The arrangement scrolls just enough to show the whole row; if it already fits, nothing moves.
- The `v` on the first ribbon folds a track's rows into one line; click that line to unfold.
- `Shift+O` hides or shows the rows of every track. While they are hidden, tools without
  blocks are drawn over the track as they were before D192.

### Blocks

| Do this | To get this |
|---|---|
| Drag along the title strip of an open row | A block over those grid cells |
| Double-click empty space, or `+ Block` | A one-bar block |
| Drag a block's title | Move it (`Option`: copy it) |
| Drag an edge of the title | Stretch: the curve scales with the block |
| Drag an edge below the title | Longer or shorter: the curve keeps repeating |
| `Loop` button, `[` and `]` | Another loop length |
| `Split`, `Cmd+E` | Split at the playhead, else in the middle |
| `Copy`, `Cmd+D` | A copy right after the block |
| `Cmd+C`, `Cmd+V` | Copy a block, paste it into the open row |
| `0` | Block on or off |
| `Delete` | Remove the block (or the selected point) |
| `Whole song` | Drop the blocks; one curve repeats through the song again |

Drags snap to the grid. `Cmd` goes off the grid; `Shift` moves a tenth as fast, off the grid.
A block that is dragged over another one cuts it only where it is dropped.

### Points

- Click the curve to add a point, drag to move it, `Option`-drag to bend the segment,
  double-click to delete. The first and last points stay.
- The box in the row's header shows the value in real units ("1.50 beats back", "-4.3 dB",
  "+7 st"): of the selected point, else under the pointer, else at the playhead. Click it, or
  press `Enter`, and type an exact value.
- `Tab` and `Shift+Tab` step through the points, the arrow keys nudge the selected point or block
  (`Shift`: finer). With nothing selected, up and down open the row above or below.

### The curve bar

Under the open curve is one line of controls for the selected block (or for the tool's one curve,
when it has no blocks). Point at a control to see its result on the curve; click to keep it.

- **Draw, LFO, Envelope, Random** choose where the curve comes from. An LFO has a wave, shape,
  phase and rate: `Rate` steps through synced lengths, the `Hz` slider sets any rate. An envelope
  has attack, decay, sustain and release. Random has steps, glide, and `Again` for another pattern.
  `Amount` in the header is the depth.
- `To points`, or moving any point, turns the source into drawn points. `Simplify` goes the other
  way: the fewest points that keep the curve within 2 %.
- **Presets** opens thumbnails by category. `Save curve` keeps the current curve under `Mine`, for
  every project; there it can be renamed and removed.
- The six small curves set the segment type: line, bend, S, steps, hold, smooth spline. They act
  on the segments between the selected points, or on all of them when nothing is selected.
- `Flip` and `Reverse` turn the selection upside down or backwards.

### Several points at once

| Do this | To get this |
|---|---|
| `Shift`-drag over the curve | Select points, and that part of the time |
| `Shift`-click a point, `Cmd+A` | Add or remove one, select all |
| Drag a selected point, arrow keys | Move them together |
| Drag a handle of the box, `Option`+arrows | Scale in time or value |
| `1` to `6`, `F`, `R`, `S` | Segment type, flip, reverse, simplify |
| `Cmd+C`, `Cmd+V` | Copy the curve to any block or tool |
| `Delete` | Remove them |
| `P`, then arrows, `Enter`, `Esc` | Use the curve bar from the keyboard |

With a part selected, a source or preset fills only that part. A source placed there stays
adjustable, with a `Cycles` slider, while the part stays selected. Pasting between two tools of
the same kind keeps real values (-6 dB stays -6 dB); another kind of tool gets the same place in
its own range.

One selected point next to a smooth segment shows slope handles: drag to set the slope,
double-click for automatic. A curve holds 32 points at most.

### The tool's settings, and a block's own

`Settings` in the curve bar shows the tool's settings (a pitch tool's range, a time tool's reach).
With `Own settings` on, the selected block keeps its own copy and the tool's other blocks do not
change.

### Rows for any other parameter

Track volume and pan, EQ, compressor, every other built-in device and any hosted plug-in can have
the same rows, with the same blocks, sources, presets and curves.

- `⌥P` with a track selected, the `+` on the track's first row, or `Row for a parameter…` in the
  track's menu opens a list. The parameters you moved last come first.
- `⌥⌘`-click a control to give it a row at once.
- A new block starts flat at the present value, so nothing changes until you draw. Outside its
  blocks the parameter follows its breakpoints from the `A` view, or keeps its own value.
- `Amount` mixes between that outside value and the curve.
- `Remove row` takes away a row without blocks. Breakpoints stay in the `A` view, where the
  blocks show as tinted areas.

A row with blocks is always there. A row without blocks stays until the project is closed.

### The handle on the audio

Select a stretch of time on an audio track and a small handle appears right beside it. Drag it up or down
and a block of exactly that range is written in the matching row.

- It changes volume at first. Its arrow offers pitch, time, pan, filter and every row of the track.
- Pitch moves in whole semitones; `Shift` or `Cmd` allows anything between.
- Time: up repeats the start of the range 2, 3, 4 … 16 times; down plays it slower, to a stop.
- `⌥↑` and `⌥↓` do the same from the keyboard.
- One drag is one undo step, even when it had to add the tool. The same range again changes the
  same block.

### Over the audio

`O`, or `Over audio` in the header, also draws the open row's curve over the track's audio, with
the same points and edits.

### The waveform after the tools

Clips on a track with tools are drawn **as they sound after them**: a volume block visibly pulls
the wave down, a time curve shows the repeats, a gate shows its gaps. The original stays as a thin
outline on top, so you see both. It follows an edit within a moment; until the new picture is ready
the old one stays.

`Waveform after tools` in the open row, or `⌥O`, switches back to the original audio everywhere.
Clips of a track without tools, frozen tracks and take lanes always show their own audio.

## How it works

### Data

`core.Block` belongs to a track and names its tool in `lane`: a track lane, a clip lane, a hosted
module or a shaper device. It has `start`, `length`, `loop`, `offset`, `on`, its own `shape`, and
`own` (the block also has its own module settings). Clip-lane blocks count from the clip's start,
so they move with the clip.

- A tool **without blocks** plays its one curve through the song, exactly as before.
- A tool **with blocks** plays only inside them. Outside, the audio passes through unchanged, bit
  for bit.
- The first block takes the tool's curve, and the tool's own curve is set flat at rest. An older
  app that does not know blocks therefore plays the tool as doing nothing, not as the wrong curve.
- Blocks of one tool never overlap: a new or moved block cuts what it lands on. After two people
  edit at the same time an overlap can appear; then the later start wins.

Commands: `add_block`, `set_block`, `set_block_shape`, `set_block_on`, `split_block`,
`duplicate_block`, `remove_block`, `loop_blocks`, `blocks_range` (range moves, D151). MCP tools:
`block_add`, `block_set`, `block_set_shape`, `block_set_on`, `block_split`, `block_duplicate`,
`block_remove`, `blocks_loop`, `blocks_range`.

### Curves (D198)

`src/core/curves.zig` holds the one evaluator that both the sound and the drawing call, the
sources, and every edit of several points. A point has a segment type `seg` and a tangent `tan`
beside `x`, `y` and `bend`. A source keeps its settings in the shape (`src`, `wave`, `sp`) and
always writes its points too, so playback never needs to know about it.

In shared sessions `seg` and `tan` travel in a separate key; the old point data keeps its layout.
An older app reads the same points and plays the new types as straight or bent lines. Project
files write the new fields only when they are used.

MCP: `curve_edit` (move, scale, flip, reverse, segment, simplify, keyframes, preset), and
`src` / `wave` / `sp` / `seg` / `tan` in every tool that takes a shape. Your own curves are in
`curves.zon` in the preferences folder.

### Sound

`src/dsp/placed.zig` finds the block for each sample and fades 5 ms inside each block edge, so an
edge does not click. Blocks that touch join without a fade to rest. Tests in
`src/engine/tests.zig` compare realtime with offline and check that the audio outside blocks is
untouched. `scripts/usertest_timeline_compat.py` makes a project with every module in an older
build and checks that the new build renders it sample for sample the same.

### The waveform after the tools

`src/engine/heard.zig` renders a track with the export renderer, with everything but the clips and
the shaper tools left out, in pieces of 2^19 samples (10.9 s at 48 kHz). The picture is therefore
the engine's own sound, whatever the tool does. A piece is known by a hash of all it depends on, so
an edit renders only the pieces it can change, and a piece no tool touches is never rendered.

`src/app/heard_ctl.zig` keeps the pictures and renders the missing ones on one background thread,
only for what is on screen. `src/ui/window.zig` puts them on the GPU in 4096-slice places that are
used again; `src/ui/heard_ui.zig` draws them. The outline is the clip's own waveform with a flag in
the shader.

It leaves out the EQ, compressors, plug-ins and the fader, and the web version draws the original
audio only (it has no background thread).

### Interface

`src/ui/rows_ui.zig` draws and edits the rows, `src/ui/rows_units.zig` turns curve values into
real units and back. A block drag is previewed and written as one command on release. Tree ids:
`arrangement.track.T.row.LANE`, `.block.B`, `.point.N`, and the header's `.value`, `.add`,
`.split`, `.copy`, `.loop`, `.whole`, `.amount`, `.over`.

`src/ui/rows_auto.zig` holds the parameter rows. Such a row is the parameter's automation lane:
`Block.lane` is the lane's id. The engine reads `automation.Target.says(x)`: breakpoints first,
then the block at `x` laid over them (`dsp/placed.zig`, 5 ms fades inside the block). A plug-in
keeps the last value it was sent, so its first block also writes one breakpoint to come back to.

`src/ui/rows_grip.zig` is the handle. A new lane and block exist only a frame after they are asked
for, so a drag states what it wants and `step` writes the next missing piece each frame, all under
one coalesce key. Tree ids: `arrangement.track.T.handle` and `.handle.tool`, `.rows.add`.

Tests: `src/ui/rows_test.zig`, `scripts/usertest_timeline_tools.py`, `usertest_timeline_heard.py`,
`usertest_timeline_params.py` and `usertest_timeline_handle.py`.
