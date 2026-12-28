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

### Over the audio

`O`, or `Over audio` in the header, also draws the open row's curve over the track's audio, with
the same points and edits.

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

### Sound

`src/dsp/placed.zig` finds the block for each sample and fades 5 ms inside each block edge, so an
edge does not click. Blocks that touch join without a fade to rest. Tests in
`src/engine/tests.zig` compare realtime with offline and check that the audio outside blocks is
untouched. `scripts/usertest_timeline_compat.py` makes a project with every module in an older
build and checks that the new build renders it sample for sample the same.

### Interface

`src/ui/rows_ui.zig` draws and edits the rows, `src/ui/rows_units.zig` turns curve values into
real units and back. A block drag is previewed and written as one command on release. Tree ids:
`arrangement.track.T.row.LANE`, `.block.B`, `.point.N`, and the header's `.value`, `.add`,
`.split`, `.copy`, `.loop`, `.whole`, `.amount`, `.over`.

Tests: `src/ui/rows_test.zig` and `scripts/usertest_timeline_tools.py`.
