# The Session view

[← Guide](README.md)

The Session view is a grid of clips you launch live: one column per track, one row per
**scene**. It is the same song as the arrangement; what you launch can be captured back into
the arrangement.

![The Session view in Arrange + Session](shots/05-session.png)

## Opening it

- In the **Arrange + Session** workspace, press **Tab** to swap between Session and Arrangement
  (**⌥1** shows Session, **⌥2** Arrangement).
- In any workspace: click the main area's editor name (or its corner) and pick **Session**.

## Playing

- **Play button on a slot**: the clip starts on the next bar line (the **Quant** button at the top
  sets how long to wait; click to change it).
- **Play button on a scene** (right column): launches the whole row.
- **Stop button on an empty slot**: stops that track. **Stop All** stops everything.
- Click a slot to select it; **Return** launches the selection.

## Making clips

- **+ Scene** adds a row. **⌘D** duplicates the selected scene.
- Drag a clip to another slot to move it; **⌥-drag** copies it.
- **Double-click** an empty slot on a MIDI track for a new one-bar clip; double-click a MIDI clip
  to edit it in the piano roll.
- **Recording into a slot:** arm the track (**R**). Empty slots show a record button; click it to
  record, click again to stop on the next line. The take becomes that slot's clip and plays on.
- **Delete** removes the selected clip.
- With a clip selected, its inspector chips set launch mode, quantisation, legato, loop and
  follow actions (what plays next).

## Back to the arrangement

- **Capture** writes what you launch into the arrangement, at the song position where it played.
- Launching a clip hands its track to the Session: that track's arrangement clips go quiet.
  **Back to Arrangement** (lit while that is the case) gives every track back to the arrangement.
