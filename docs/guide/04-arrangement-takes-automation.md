# Arrangement, takes and automation

[← Guide](README.md)

The arrangement is the timeline: tracks top to bottom, time left to right.

![Tracks, an automation lane (Chords → Space) and clips](shots/04-automation.png)

## Tracks and clips

- **⌘T**, or **+ Track** / **+ MIDI** / **+ Return** under the tracks, adds a track. You can also
  right-click an empty part of the arrangement.
- Each track header has: **A** (automation), **M** mute, **S** solo, **R** arm for recording,
  **T** take lanes, the volume bar, pan, and a meter.
- **Drag files in** (audio, MIDI, `.als`, `.aaf`): audio lands on the track and at the time
  under the pointer; below the last track it makes a new track.
- Drag a clip to move it, drag its edges to trim, drag the small squares at its top corners for
  fades. **Delete** removes the selected clip, **⌘Delete** the selected track.
- **= / -** zoom, **Z** zooms to the selection. **V** switches the waveform view (the default
  colours the waveform by frequency); **⇧V** does it for one clip, **⌥V** for one track.
- **⌘G** groups the selected track, **⇧⌘G** ungroups.
- Space plays and stops. **LOOP** (or **⌘L**) loops between the brace at the top of the ruler;
  drag the brace to move it.

## Recording and takes

1. Press **R** on an audio track to arm it (the browser version asks for the microphone).
2. Press the red **record** button in the control bar: playing and recording start together.
3. Press **Space** to stop. The recording becomes a clip.

**Loop recording makes takes.** With **LOOP** on, every pass over the loop is kept:

- The last pass stays on the track; earlier passes go to lanes *Take 1*, *Take 2* … under it.
  **T** in the track header shows or hides them.
- **Drag across a part of a take** to copy that part to the main lane ("comping"). **⌥-drag**
  moves the clip instead.
- Each take lane has a **rating** (0–5), **Promote** (make it the main lane), **Flatten** (keep
  the comp, delete the takes), **+** (new empty lane) and **x** (remove the lane).

## Automation

Anything that moves can be automated: volume, pan, the built-in devices, plugin parameters.

- Click **A** in a track header to open its automation strip.
- **+Lane** lists the parameters you can automate. Or **⌘-click** any control to add a lane for it.
- **Click** on a lane to add a point, **drag** to move it, **double-click** or **Delete** to
  remove it. **⌥-drag** a point bends the curve.
- Each segment has a shape: curve, S-curve, step or hold. Click the shape chip, or press **S**.
- **Draw** (or **B**) is a pencil: drag across the lane to draw.
- Drag on an empty part of a lane to select several points; **⇧-click** adds or removes one.
  **⌘C / ⌘V** copy and paste at the playhead.
- **Follow** (on by default): moving a clip moves the automation under it.
- **Gain** shows the clip gain line on clips.

**Recording automation:** turn on **AUTO** in the control bar and play; moving a control writes
its lane.
