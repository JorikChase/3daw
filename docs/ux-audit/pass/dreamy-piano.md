# UX pass results

61 nodes poked; focus walk visited 30 distinct nodes in 30 Tab presses.

| pattern | n | edited | dead | no hover | cursor | bad cursor | undo fails | errors | < 16 pt |
|---|---|---|---|---|---|---|---|---|---|
| `area.divider.bottom` | 1 | 0 | 1 |  | resize_ns |  |  |  | 1 |
| `area.divider.headers` | 1 | 0 |  |  |  |  |  |  | 1 |
| `area.editor.devices` | 1 | 0 |  |  |  |  |  |  |  |
| `area.editor.piano` | 1 | 0 |  |  |  |  |  |  |  |
| `arrangement.ruler` | 1 | 0 | 1 |  |  |  |  |  |  |
| `arrangement.track.N.add_mod.envelope_follower` | 1 | 1 |  |  | pointing_hand |  |  |  |  |
| `arrangement.track.N.add_mod.lfo` | 1 | 1 |  |  | pointing_hand |  |  |  |  |
| `arrangement.track.N.add_mod.macro` | 1 | 1 |  |  | pointing_hand |  |  |  |  |
| `arrangement.track.N.add_mod.random` | 1 | 1 |  |  | pointing_hand |  |  |  |  |
| `arrangement.track.N.header` | 3 | 0 |  |  |  |  |  |  |  |
| `arrangement.track.N.header.arm` | 3 | 3 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.automation` | 3 | 0 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.gain` | 3 | 3 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.mute` | 3 | 3 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.pan` | 3 | 3 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.resize` | 3 | 0 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.solo` | 3 | 3 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.midi_clip.N` | 3 | 0 |  |  |  |  |  |  |  |
| `piano_roll.chord` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.ghosts` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.grid` | 1 | 1 |  | 1 |  |  |  |  |  |
| `piano_roll.note.N` | 3 | 0 |  |  |  |  |  |  | 3 |
| `piano_roll.note.N.end` | 3 | 0 |  |  |  |  |  |  | 3 |
| `piano_roll.others` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.ruler` | 1 | 0 | 1 |  |  |  |  |  |  |
| `piano_roll.scale_mode` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.scale_root` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.tool.draw` | 1 | 0 | 1 |  | pointing_hand |  |  |  |  |
| `piano_roll.tool.select` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `piano_roll.velocity` | 1 | 0 | 1 |  |  |  |  |  |  |
| `piano_roll.velocity.N` | 3 | 0 |  |  |  |  |  |  | 3 |
| `transport.auto_record` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `transport.join` | 1 | 0 |  |  |  |  |  |  |  |
| `transport.loop` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `transport.play` | 1 | 0 | 1 |  | pointing_hand |  |  |  |  |
| `transport.stop` | 1 | 0 | 1 |  | pointing_hand |  |  |  |  |
| `transport.tempo` | 1 | 1 |  |  |  |  |  |  |  |

## Problems

- `area.divider.bottom` (separator, click): dead
- `arrangement.ruler` (ruler, click): dead
- `piano_roll.grid` (grid, click):  no-hover
- `piano_roll.ruler` (ruler, drag): dead
- `piano_roll.tool.draw` (button, click): dead
- `piano_roll.velocity` (lane, drag): dead
- `transport.play` (toggle, click): dead
- `transport.stop` (button, click): dead

## Focus order (first Tab presses)

`arrangement.track.1.header`, `arrangement.track.1.header.mute`, `arrangement.track.1.header.solo`, `arrangement.track.1.header.arm`, `arrangement.track.1.header.automation`, `arrangement.track.106.header`, `arrangement.track.106.header.mute`, `arrangement.track.106.header.solo`, `arrangement.track.106.header.arm`, `arrangement.track.106.header.automation`, `arrangement.track.106.add_mod.lfo`, `arrangement.track.106.add_mod.random`, `arrangement.track.106.add_mod.envelope_follower`, `arrangement.track.106.add_mod.macro`, `arrangement.track.326.header`, `arrangement.track.326.header.mute`, `arrangement.track.326.header.solo`, `arrangement.track.326.header.arm`, `arrangement.track.326.header.automation`, `arrangement.track.326.add_mod.lfo`, `arrangement.track.326.add_mod.random`, `arrangement.track.326.add_mod.envelope_follower`, `arrangement.track.326.add_mod.macro`, `arrangement.track.508.header`, `arrangement.track.508.header.mute`, `arrangement.track.508.header.solo`, `arrangement.track.508.header.arm`, `arrangement.track.508.header.automation`, `arrangement.track.822.header`, `arrangement.track.822.header.mute`
