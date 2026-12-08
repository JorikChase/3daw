# Take lanes and automation editing (D31, D69; prerequisite for D75)

Status: built on `claude/takes-automation`. Code: `src/core/auto_takes.zig` (model + commands),
`src/ui/takes_ui.zig` (take lanes), `src/ui/autoedit_ui.zig` (automation editing),
`src/ui/automation_ui.zig` (lane drawing), engine curve in `src/engine/automation.zig`.
Tests: `src/core/auto_takes.zig` (model) and `src/ui/takes_auto_test.zig` (UI hit tests,
headless). Clean-room: behaviour modelled on what Live 12 comping and Pro Tools playlists do,
no code or assets from either.

Screenshots (Drums with a shaped Gain lane and a Pan sine; "Vox takes" with two take lanes,
comped from Take 1 at bar 2 and Take 2 at bars 3.25–4):

| Look | Arrangement | Parameter picker |
|---|---|---|
| Classic | ![](takes-automation/classic-takes-automation.png) | ![](takes-automation/classic-parameter-picker.png) |
| Console | ![](takes-automation/console-takes-automation.png) | ![](takes-automation/console-parameter-picker.png) |

## Take lanes

Builds on the playlists already on main: a take lane is a `Track.playlists` entry, a clip's
`lane` says which lane it sits on, lane 0 is the main (comp) lane.

- **Loop-record makes takes.** When the loop is on and a recording crosses the loop end,
  `pollRecorded` commits `add_loop_takes` instead of `add_clip`. The engine writes one
  continuous file, so each pass becomes a clip pointing at its slice of that file. Earlier
  passes go to new lanes "Take n"; the last pass stays on the main lane; lanes are shown.
  A tail shorter than a 16th is dropped. The media length is checked before anything changes,
  so a failing command leaves no lanes behind. The lane count is capped at 64.
- **Comp by swiping.** Dragging across a clip on a take lane copies that range to the main lane
  (`comp_playlist`), cutting whatever was there. Alt+drag moves the clip instead. Comped ranges
  are highlighted on the take lanes.
- **Show/hide per track** with the `T` button in the track header
  (`arrangement.track.{id}.header.takes`, command `set_track_lanes_shown`).
- **Lane header buttons:** rating (cycles 0–5), Promote (swap the lane with the main lane),
  Flatten, `+` (new empty lane), `x` (remove the lane).
- **Flatten** (`flatten_takes`) keeps the main lane as it is, deletes every take lane, and hides
  the lanes.

## Automation

- **Any parameter.** The `+Lane` button in the track's automation strip opens a picker that
  lists Volume, Pan, EQ bands that are on, shaper, fx parameters and plugin parameters. Mixer,
  our devices and plugin params all go through the same lane model.
- **Breakpoints.** In the Edit tool, a click on a lane adds a point; dragging a point moves it;
  a double-click or Delete removes points.
- **Curves.** Each point has a bend (tension, set by Alt+dragging a point) and a segment shape:
  curve, S-curve, step, hold. The shape chip on the lane and the `S` key cycle it. The engine
  and the UI now use the same segment function (`auto_takes.segment`), so what you see is what
  plays (before, the UI drew a pow curve the engine didn't use).
- **Draw/pencil.** The `Draw` button or the `B` key toggles the pencil: a stroke writes a point every 8 pt and
  replaces the points under its range, as one undo step (`add_auto_points` with a replace range).
- **Select / copy / paste / stretch.** Drag on an empty part of a lane to rubber-band select;
  Shift-click toggles a point. Dragging a selected point moves the whole group. The grips at the
  top of the selection bracket stretch it in time around the opposite edge. ⌘C copies; ⌘V pastes
  at the playhead, replacing that range.
- **Lock to clips** (`Follow`, on by default). Moving a clip on the same track moves the
  automation under it.
- **Clip envelopes.** Clip gain (A54) is the envelope the model has. The `Gain` button and the
  arrangement's right-click Show ▸ "Clip gain lines" toggle its lines.
- **Hover/press states.** Every new control is a `states_ui` kind (buttons, handles with an
  ew-resize cursor), so it gets the look's hover/press styling in every look.

## MCP

New tools, generated from the commands:

| Tool | Does |
|---|---|
| `auto_points_add` | add several points, optionally replacing a tick range |
| `auto_points_edit` | move/retime several points at once |
| `auto_points_remove` | remove several points |
| `auto_point_set_shape` | set a segment's shape |
| `takes_add_loop` | split a recording into loop takes |
| `takes_flatten` | flatten the comp and drop the take lanes |

Existing playlist tools (`comp_playlist`, `swap_playlist`, `rate_playlist`, `remove_playlist`,
`add_playlist`, `set_clip_lane`, `set_track_lanes_shown`) do the rest.

UI tree ids (for `ui_click` / `ui_drag`):
- `arrangement.track.{id}.header.takes`
- `arrangement.track.{id}.take_lane.{playlist}` and `….{rate|promote|remove|flatten|add}`
- `arrangement.clip.{id}.link`
- `arrangement.track.{id}.automation.{lane|draw|follow|gain}`
- `automation.lane.{id}.shape`, `automation.lane.{id}.stretch.{left|right}`
- `automation.picker.item.{n}`
- `automation.selection` (value `{count, tool}`)

## Gaps

- **No bezier handles.** A curve is bend/tension plus the four shapes; there are no per-point
  in/out handles.
- **Clip envelopes** exist only for gain. There are no per-clip parameter envelopes, and no
  automation inside MIDI clips. The model has no place for them yet.
- **Lock to clips** follows only moves on the same track. A move to another track, a copy, or a
  trim leaves the automation where it is.
- **Comp highlight** matches clips by media and alignment, so it shows for audio takes. MIDI
  takes comp but aren't highlighted.
- **Loop takes** use the loop as it is when the recording is committed. Changing the loop
  during the recording isn't tracked. MIDI loop recording still makes one clip.
- **Picker** shows the parameters a fixed-size list holds. There is no search and no recently
  used list.
- **Screenshots** show no selection bracket: the injected rubber-band drag didn't select in the
  live app (the headless tests cover it).
- Pre-existing and not from this branch: `zig build test-mcp` fails on `eq_set_band` band 9
  (BadValue); it fails on main too.
