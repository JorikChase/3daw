# UX pass results

76 nodes poked; focus walk visited 54 distinct nodes in 80 Tab presses.

| pattern | n | edited | dead | no hover | cursor | bad cursor | undo fails | errors | < 16 pt |
|---|---|---|---|---|---|---|---|---|---|
| `area.divider.bottom` | 1 | 0 | 1 |  | resize_ns |  |  |  | 1 |
| `area.divider.headers` | 1 | 0 |  |  |  |  |  |  | 1 |
| `arrangement.add_midi_track` | 1 | 1 |  |  |  |  |  |  |  |
| `arrangement.add_return` | 1 | 1 |  |  |  |  |  |  |  |
| `arrangement.add_track` | 1 | 1 |  |  |  |  |  |  |  |
| `arrangement.ruler` | 1 | 0 | 1 |  |  |  |  |  |  |
| `arrangement.track.N.clip.N` | 3 | 0 |  |  | open_hand |  |  |  |  |
| `arrangement.track.N.clip.N.fade_in` | 3 | 3 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.clip.N.fade_out` | 3 | 0 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header` | 3 | 0 |  |  |  |  |  |  |  |
| `arrangement.track.N.header.arm` | 3 | 3 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.automation` | 3 | 0 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.fold` | 1 | 0 |  |  | pointing_hand |  |  |  | 1 |
| `arrangement.track.N.header.gain` | 3 | 1 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.mute` | 3 | 1 |  |  | pointing_hand |  |  |  | 3 |
| `arrangement.track.N.header.pan` | 3 | 1 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.resize` | 3 | 0 |  |  |  |  |  |  | 3 |
| `arrangement.track.N.header.solo` | 3 | 1 |  |  | pointing_hand |  |  |  | 3 |
| `device_panel.add_eq` | 1 | 1 |  |  |  |  |  |  |  |
| `device_panel.add_shaper` | 1 | 1 |  |  |  |  |  |  |  |
| `device_panel.device.N` | 3 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.collide` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.display` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.freeze` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.phase` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.post` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.pre` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.range` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.scale` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.speed` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bar.tilt` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.bypass` | 3 | 0 |  |  |  |  |  |  | 3 |
| `device_panel.device.N.curve` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.device.N.param.N` | 3 | 0 |  |  |  |  |  |  | 3 |
| `device_panel.device.N.resize` | 3 | 0 |  |  |  |  |  |  | 3 |
| `device_panel.device.N.sidechain` | 1 | 0 |  |  |  |  |  |  |  |
| `device_panel.rack` | 1 | 0 | 1 |  |  |  |  |  |  |
| `device_panel.tab.N` | 3 | 0 |  |  |  |  |  |  |  |
| `transport.auto_record` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `transport.join` | 1 | 0 |  |  |  |  |  |  |  |
| `transport.loop` | 1 | 0 |  |  | pointing_hand |  |  |  |  |
| `transport.play` | 1 | 0 | 1 |  | pointing_hand |  |  |  |  |
| `transport.stop` | 1 | 0 | 1 |  | pointing_hand |  |  |  |  |
| `transport.tempo` | 1 | 1 |  |  |  |  |  |  |  |

## Problems

- `area.divider.bottom` (separator, click): dead
- `arrangement.ruler` (ruler, click): dead
- `device_panel.rack` (scroll_area, drag): dead
- `transport.play` (toggle, click): dead
- `transport.stop` (button, click): dead

## Focus order (first Tab presses)

`arrangement.track.1.header`, `arrangement.track.1.header.mute`, `arrangement.track.1.header.solo`, `arrangement.track.1.header.arm`, `arrangement.track.1.header.fold`, `arrangement.track.1.header.automation`, `arrangement.track.1.add_mod.lfo`, `arrangement.track.1.add_mod.random`, `arrangement.track.1.add_mod.envelope_follower`, `arrangement.track.1.add_mod.macro`, `arrangement.track.205.header`, `arrangement.track.205.header.mute`, `arrangement.track.205.header.solo`, `arrangement.track.205.header.arm`, `arrangement.track.205.header.automation`, `arrangement.track.207.header`, `arrangement.track.207.header.mute`, `arrangement.track.207.header.solo`, `arrangement.track.207.header.arm`, `arrangement.track.207.header.automation`, `arrangement.track.208.header`, `arrangement.track.208.header.mute`, `arrangement.track.208.header.solo`, `arrangement.track.208.header.arm`, `arrangement.track.208.header.automation`, `arrangement.track.209.header`, `arrangement.track.209.header.mute`, `arrangement.track.209.header.solo`, `arrangement.track.209.header.arm`, `arrangement.track.209.header.automation`, `arrangement.track.210.header`, `arrangement.track.210.header.mute`, `arrangement.track.210.header.solo`, `arrangement.track.210.header.arm`, `arrangement.track.210.header.automation`, `arrangement.track.211.header`, `arrangement.track.211.header.mute`, `arrangement.track.211.header.solo`, `arrangement.track.211.header.arm`, `arrangement.track.211.header.automation`
