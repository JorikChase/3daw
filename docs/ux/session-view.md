# Session view (D75)

Status: built on `claude/session-view`. It is clean-room (D2/D6): it follows how a Live-style clip
launcher behaves, using 3DAW's own model, drawing and names.

Code:
- `src/core/session.zig`: the model and commands.
- `src/engine/render.zig` + `engine.zig`: playback.
- `src/app/session_ctl.zig`: launching, capture and slot recording.
- `src/ui/session_ui.zig`: the editor.
- `src/io/als.zig` + `als_write.zig`: `.als` import and export.

Tests:
- `src/core/session.zig`: model.
- `src/engine/tests.zig`, `D75 session: …`: engine.
- `tests/app/flow.zig`, `app D75: …`: app + MCP.
- `src/ui/session_test.zig`: UI hit tests.
- `src/io/als_write.zig`, `D75: …`: `.als` round trip.
- `src/io/project_file.zig`, `json round trip v7`: project file.

## Screenshots

The demo has five tracks (Drums, Perc and Pad on audio; Bass and Lead on MIDI) and seven scenes.
In each shot:
- the Chorus scene is playing, with green triangles and loop progress under the playing slots;
- the Drums clip in Drop has been launched and waits for the next bar;
- Pad's Chords clip is selected, so the inspector shows its legato, loop and follow (next / other,
  A 75 %, after 2 loops) settings;
- Back to Arrangement is lit.

| Look | Session view |
|---|---|
| Classic | ![](session-view/classic-session.png) |
| Console | ![](session-view/console-session.png) |
| 3die | ![](session-view/3die-session.png) |

## Where it lives

In the **Arrange + Session** preset, **Tab** swaps the main area between the arrangement and the
Session view (`view.main.swap`, already in the preset); ⌥1 focuses it. Any area can show it: pick
"Session" from the area's editor chip. It uses the theme tokens and `View.button`, so every look
draws it in its own style. Hover and press come from the shared state overlay (slots are grab
targets, buttons are buttons).

Layout, top to bottom:
- A toolbar: global quantisation chip, **Capture**, **Back to Arrangement** (lit while any track
  follows the session).
- One column per audio/MIDI track, 93 pt wide (R18): a title, one slot per scene, and a clip stop
  button at the bottom.
- A scene column on the right: one launcher per scene, **+ Scene** and **Stop All**.
- A launch-settings inspector for the selected clip.
- The mouse wheel scrolls the scene rows.

## Model

- **Scenes** are rows: `Project.scenes`, in order, each with an id, a name and a colour.
- **A session clip is an ordinary clip.** A `Clip` / `MidiClip` whose `lane` is a scene id sits
  in that scene's slot on its track. `lane` already held a playlist id (D69), and scene ids come
  from the same counter. So:
  - every arrangement path that plays, draws or exports `lane == none` clips leaves session clips
    alone;
  - notes, warp markers, gain envelopes and linked content work on them unchanged.

  A session clip's `start` is 0 and its `length` is the loop length.
- **`Launch`** (per clip):
  - mode: trigger / gate / toggle / repeat;
  - quantisation: global, none, 8 / 4 / 2 / 1 bar, 1/2 … 1/32;
  - legato;
  - loop on/off (off = a one-shot);
  - a follow action: A and B with chance, after *n* loop passes or after a time. Actions are
    none, stop, again, previous, next, first, last, any, other, jump.
- `Project.launch_quant` is the global quantisation (default 1 bar).
- **Commands**, each one undo step and synced over collab. The MCP tool names are in brackets:
  - `add_scene` (`scene_add`), `remove_scene`, `set_scene`, `duplicate_scene`;
  - `add_session_clip` (`session_clip_add`);
  - `set_clip_slot` (`clip_set_slot`: move or copy between slots and the arrangement);
  - `set_clip_launch` (`clip_set_launch`);
  - `set_launch_quant` (`session_set_quant`);
  - `capture_session` (`session_capture_spans`).
- **Saved and synced:**
  - `project.json` v7 adds scenes, `launch_quant` and `launch` on clips; older files load with
    no scenes.
  - Collab has a `scene` entity and an `order:scenes` movable list, in both the Zig schema and
    libcollab.
  - The session commands keep one clip per slot. Other edits (a plain clip move, a concurrent
    collab edit) can leave two; then the first one in the track's lists is the slot's clip.

## Playback (engine)

Launching is a transport action, not an undo step: `TransportCmd.session` carries an
`engine.SessionCmd`:
- launch / release a clip, or the stop button (clip 0);
- scene;
- stop all;
- back to arrangement.

Behaviour:
- **Sample-accurate on the grid.** A launch or stop waits for the next line of its quantisation
  step in song time (bars from 0), computed from the song position when the command arrives. The
  renderer splits its block at that sample. A launch from a stopped transport starts it and
  plays at once.
- **A session clock** (samples played) times everything after the launch, so the arrangement loop
  wrapping does not disturb session clips:
  - the loop position;
  - follow actions (after `count × length` or `time`);
  - one-shot ends;
  - repeat retriggers.
- **Tracks follow the session or the arrangement.** Launching a clip puts its track on the
  session: the arrangement clips and notes of that track go silent until **Back to Arrangement**.
  Stopping a session clip leaves the track silent, on the session.
- **Modes:**
  - **trigger:** press launches; pressing again restarts.
  - **gate:** release stops (quantised).
  - **toggle:** the second press stops.
  - **repeat:** while held, the clip restarts on every quantisation step; release stops it.
  - **legato:** the new clip starts at the playing clip's loop position.
- **Follow actions** pick with deterministic dice (`session.followPick`: clip id + launch
  count), so offline and realtime choose the same clip.
- **Offline == realtime.** `engine.Range.session` is a timed script of the same commands, applied
  at their exact samples. The tests drive the realtime path with odd block sizes and the same
  script offline, and compare the output bit for bit. The script covers scenes, gate, toggle,
  repeat, legato, follow A/B with chance, a one-shot and stop-all.
- Audio session clips play through the arrangement clip renderer at their loop position, so warp,
  gain, fades and the gain envelope apply. MIDI session clips play their notes, cut at the loop
  end, through the track's instrument.
- The audio thread writes each track's session state every cycle, in atomics. The UI and
  `status_get` read it: the playing clip, a queued clip or stop, the loop phase, and whether the
  track is on the session. Started and stopped clips also go to a ring, for capture.

## App, MCP and the UI

MCP tools (transport actions):
- `session_clip_launch` {clip, release}
- `session_track_stop` {track}
- `session_scene_launch` {scene}
- `session_stop_all`
- `session_back_to_arrangement`
- `session_capture` {on}
- `session_slot_record` {track, scene}

`status_get` gains:
- `session[]`: {track, playing, queued, queued_stop, phase, on_session};
- `back_to_arrangement`;
- `session_capture`;
- `slot_recording`.

**Capture to the arrangement** (`session_capture` on, or the Capture button). Everything the
session plays is written into the arrangement at the song position where it played: one clip per
loop pass, copies of the slot's content, with the right start inside the loop. The capture is one
command (one undo step) per batch, written as clips stop. **Back to Arrangement** then plays them
as arrangement clips.

**Record into a slot.** An armed track's empty slot shows a record button. A click:
- arms the track if needed;
- starts recording (and the transport);
- marks the next quantisation line as the clip's start.

A second click (or launching another clip on that track) ends the recording on the following
line. The take is trimmed to those lines and becomes the slot's clip, and that clip launches.
Audio and MIDI both work. A new transport command, `rec_off`, ends recording without stopping
playback.

UI, mouse:
- A slot's ▶ launches its clip; releasing the button releases gate and repeat clips.
- An empty slot's ■ stops the track. On an armed track the empty slot shows ● (record into the
  slot).
- Clicking a slot selects it and shows its launch settings in the inspector. Each inspector chip
  cycles one setting: mode, quantisation, legato, loop, follow, A, B, chance, after *n*.
- Dragging a clip to another slot moves it; with ⌥ it copies.
- Double-clicking an empty MIDI slot makes a one-bar clip; double-clicking a MIDI clip opens it in
  the piano roll.

UI, keys (while the session has focus):
- ⏎ launches the selection.
- ⌫ deletes it.
- ⌘D duplicates its scene.

Queued launches and stops blink on the beat.

MCP tree ids:
- `session`, with value {scenes, quant, capture, first_row};
- `session.track.{track}.slot.{scene}`, with value {clip, playing, queued, selected};
- `session.track.{track}.slot.{scene}.launch`;
- `session.track.{track}.stop`;
- `session.scene.{scene}.launch`;
- `session.ctl.{back|quant|capture|add_scene|stop_all|mode|launch_quant|legato|loop|follow|follow_a|follow_b|chance|after}`.

## Live sets (.als)

**Import.** Clips in Live's clip slots go into their scene's slot:
- each is built like an arrangement clip at 0 covering its loop region;
- with launch mode, quantisation, legato, loop and follow actions (A/B, chances as a percentage
  of A, linked passes or a time, jump targets);
- scene names and colours come along, and so does the set's global quantisation.

Scenes are only created when the set has a slot clip with something to play, so
arrangement-only sets import exactly as before.

**Export.** Every audio and MIDI track gets one clip slot per scene (Live needs the same count
everywhere; 8 when the project has no scenes), and group tracks get their group slots too. The
export also writes:
- the scene list (names, colours);
- session clips with their loop region and launch settings;
- the global quantisation.

**Round trip.** 3daw → als → 3daw → als → 3daw keeps scenes, slots, loop lengths, audio start in
the sample, notes and every launch setting (test). The opt-in sweep over 20 local sets passes with
no differences; one of them has 65 slot clips.

## Gaps

- **Mixer:** no mixer strips, sends or returns under the grid. Group and return tracks have no
  column, and there is no crossfader.
- **Scenes** have no own tempo or time signature (Live's scene tempo), no scene follow actions,
  and no renaming in the UI (MCP `scene_set` does it). Slots cannot drop their stop button
  ("has stop" is always on).
- **Quantisation** has no triplet steps: Live's triplet values import as the straight step below.
- **Clip editing:** no session-clip start/end markers separate from the loop. A session clip
  always plays its loop region from the start; a one-shot plays it once.
- **Arrangement:** no "Back to Arrangement" button in the arrangement view (it is in the Session
  toolbar and on MCP). Capture assumes the arrangement loop is off while capturing.
- **Recording into a slot** records every armed track, but only the target track's take goes into
  the slot (the others go to the arrangement). The recorded clip launches at its quantisation
  after the take is committed, not seamlessly on the last line.
- **Follow actions** skip empty slots and stay in the track's own column (no Live-style follow
  action groups split by empty slots).
- **MIDI:** session notes still sounding at a loop end are cut there, and a launch into the
  middle of a note does not start that note.
- **Keyboard:** no MIDI-mapping or keyboard launching of slots yet (beyond ⏎ on the selection).
