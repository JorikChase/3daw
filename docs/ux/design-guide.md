# 3DAW design guide

How the interface looks and behaves, and the rules a new panel, control or look has to keep. The
numbers are the ones in the code; where a rule is tested, the test is named.

![Production preset in the default look](../tests/interface/shots/26-preset-production.png)

## Principles

1. **The song first.** The timeline keeps its room. When a window gets small, side panels give way
   before it does.
2. **Live's gestures.** Clicks, drags and shortcuts work as in Ableton Live unless there is a reason
   not to (D10, D154). The drawing, names and icons are our own (D6).
3. **Every value works the same way**, in every panel (D193).
4. **A look changes how things look, never where they are.** Places, ids and hit areas are the same
   in all looks.
5. **Point to see, click to keep.** Looks, colours, layouts and curves show their result while the
   pointer is on them.
6. **Almost nothing moves** (D36). Changes are instant. A few looks have small movements, with a
   switch.
7. **Say what is wrong.** A key that cannot act says why in the status line.
8. **Everything has a name**, so tooltips, keyboard focus and MCP all work on the same controls.

## Controls and gestures

### Values

Any number, knob, slider or fader:

| Do | Get |
|---|---|
| Drag up or down | Change it. `Shift` is finer |
| Double-click | Back to its initial value |
| `Return` or a digit | Type a value, with a unit if you like: `1.2 kHz`, `-6 dB`. `Esc` cancels |
| `⌘C`, `⌘V` with the pointer on it | Copy it with its unit, paste it into another. Units convert; the range is kept |
| `Tab`, then the same keys | The same without a mouse. `↑` `↓` nudge |

![Typing a value](../tests/interface/shots/01-value-volume-typing.png)

Each is one undo step and shows a short note by the control. Things you draw count as content, not as
values: notes, clips, EQ points and curve points keep their own double-click.

For a new panel: add a row for the control in `read` and `write` in `src/ui/values_ui.zig` and it has
all of this. `values_test.zig` goes through every value in the app.

### Selecting

- Clicking a track, in the timeline or in the mixer, selects **only** that track: a clip or time range
  selected elsewhere is let go. `S`, `C` and `Delete` then mean the track you see marked.
- `Shift` extends, `⌘` adds.
- What was just added is selected and scrolled into view.
- `Esc` steps out: first a menu or text field, then the browser (the keys go back to the timeline),
  then the selection.

### Buttons and menus

- An on/off button is **filled** with its colour when on; the colour alone never carries the meaning.
- The right button opens a list of what can be done there (D170). The keys are shown beside the items.
- Resting the pointer for about 0.4 s shows the control's name.
- Smallest target: 12 × 12 pt, also where the drawing is thinner. `responsive_test.zig` checks this for
  every preset in seven window sizes.

## Space and size

All sizes are in points at 100 %.

| What | Size |
|---|---|
| Steps for gaps and padding | 2, 4, 6, 8, 12, 16, 24 |
| Panel header | 22 |
| Row in a device or box | 18 |
| Row in a menu | 20 |
| Row in the command palette | 28 |
| Track height | 48 by default, 22 at least |
| Corner radius in the default look | 2 for controls, 4 for larger pieces |
| Between docked panels | 1 |

- Panels touch; a line separates them, not a gap or a shadow. Only what floats has a shadow.
- Align labels in one column and values in the next.
- A label that does not fit is cut with "…" and the full text shows on pointing. A button's word is
  not cut: make the button wider, or write the word in small letters.
- Check a new panel at 800 × 500, 1024 × 640 and 1440 × 900. A panel that would fall below its `min`
  is left out until there is room.

## Type

| Size | For |
|---|---|
| 9 | Small labels, units, readouts in tight places |
| 10 | Buttons, tooltips |
| 11 | Normal text, lists, track names |
| 18 | Large readouts |

Text is Inter. Labels use sentence case. A look may set its module titles in capitals.

## Colour

Every colour has one job. A panel asks for the job, never for a colour:

| Token | Job |
|---|---|
| `bg.app`, `surface.panel`, `surface.raised`, `surface.inset` | Behind everything; a panel; a header or button; a well you type or draw in |
| `text.primary`, `text.secondary`, `text.dim` | Values and names; labels; hints |
| `accent` | What is chosen or on |
| `modulation` | What moves by itself |
| `automation` | Automation lines and points |
| `state.play`, `state.record`, `state.warn` | Playing; recording or a fault; a warning |

- **Text is at least 4.5:1** on what it stands on. `panel_looks_test.zig` checks the three text colours
  in every look with every palette.
- **Text on a coloured fill** (clip, lit button, badge) comes from `inkOn` in `src/ui/theme.zig`: the
  look's own colour if it reads, else black or white. Never set black or white by hand.
- Track colours are the user's. Use them for the track, its clips, its strip; not for states.
- Red means recording or a fault, nothing else.

## States

| State | Looks like |
|---|---|
| Pointed at | A light wash over the control, at once |
| Pressed | A stronger wash |
| On | Filled with its colour, text from `inkOn` |
| Selected track | Lighter name plate in the timeline, a light line around the strip in the mixer |
| Panel with the keys | A thin line in the accent colour around it |
| Keyboard focus | A 2 pt ring outside the control; only after `Tab` |
| Off or bypassed | Dim text, no fill |
| Empty | One line saying what goes here, and a button that does it |

## What floats

Menus, tooltips, dialogs and floating panels lie on **clear glass** (D187): a bright rim and a hint of
what is behind. Those made of text (menus, palette, help, tooltips, dialogs) have an 85 % fill, so
nothing behind them mixes with the words. Docked panels are solid. Layouts ▸ Glass or macOS "Reduce
transparency" makes everything solid.

![A menu over clips](../tests/interface/shots/known-menu-classic.png)

In code: `float_glass.list` for a list of text, `float_glass.panel` for a dialog.

## Looks, palettes and panels

- A **look** is shape and drawing: corners, frames, knobs, meters, how waveforms are drawn. There
  are 23 in the list.
- A **palette** is the colours of any look, or your own, made from three picks: background, main,
  second. The rest is derived and kept readable.
- The app has one look and one palette. **Any panel can have its own** (D196): right-click a panel ▸
  Customize ▸ Look. It is saved with the layout.

How they combine, strongest first: the panel's palette, the panel's look, the app's palette, the app's
look. Choosing a look goes back to that look's own colours, so pick the look first.

![Four looks at once](../tests/interface/shots/09-panels-mixed-3.png)

All of it is in **Layout & Look** (`⌘⌥⇧W`): point at a card and the app shows it, click to keep it,
`⌘Z` to go back.

![Layout & Look](../tests/interface/shots/22-sheet-panels-hover.png)

### Add a look

1. Copy a file in `design/themes/` that is close, and give it a new `id`, `name` and `about`. `extends`
   names the look it builds on; leave out what stays the same.
2. Set `skin`: `studio` is the plain drawing. The others (`console`, `terminal`, `field`, `minimal`,
   `die`, `hud`) draw framed instruments and read all the options below.
3. Colours go in `color`, by job (see above). Tool colours go in `tool`.
4. Shape goes in `shape`, one entry per kind of element: `panel`, `device`, `display`, `control`,
   `chip`, `button`, `header`, `area.header`, `track.header`, `clip`, `transport`, `readout`,
   `overlay`. Each has `corner`, `size`, `frame`, `stroke`.
5. `control`, `type` and `viz` choose the knob, meter, capitals and how sound is drawn. Leave `glow`
   at 0 unless the look is about light.
6. Add it to `themes` in `src/ui/settings_menu.zig`, then run `zig build test-ui`. The swatch test
   prints the line to paste into `swatches` in `src/ui/layout_look_ui.zig`.
7. Look at it: `scripts/looks_pass.py` takes every look in every layout.

A look file cannot set positions, ids or hit areas: `theme.zig` puts those back to the app's own values. The tests then check
that nothing moved (`theme_test.zig`) and that text reads (`panel_looks_test.zig`).

Everything in a look must be ours: no pictures, fonts, icons or names from other products. If a look
follows a study, write it down, as in [hud-look-study.md](hud-look-study.md).

## Workflow presets

Six layouts, each for one kind of work (D160), on `⌃⌥2` to `⌃⌥7`; `⌃⌥1` is Arrange + Session.

| | Preset | The panel that matters most |
|---|---|---|
| `⌃⌥2` | [Production](../tests/interface/shots/26-preset-production.png) | Step sequencer and note editor |
| `⌃⌥3` | [Mixing](../tests/interface/shots/27-preset-mixing.png) | Mixer, and one device large |
| `⌃⌥4` | [Mastering](../tests/interface/shots/28-preset-mastering.png) | Main's devices, one of them large |
| `⌃⌥5` | [Sound design](../tests/interface/shots/29-preset-sound_design.png) | The synth |
| `⌃⌥6` | [Recording](../tests/interface/shots/30-preset-recording.png) | Tall tracks with their inputs |
| `⌃⌥7` | [Editing](../tests/interface/shots/31-preset-editing.png) | A wide timeline |

Rules for a preset:

- It moves panels. It does not change gestures, shortcuts, the look or the song.
- One panel is the biggest, and the timeline is always there.
- After a switch the keys belong to the timeline. Mastering selects Main; leaving it goes back to the
  track selected before.
- Each extra panel has a key to hide it, and a `min` below which it is left out.
- Changes the user makes are remembered. "Reset layout" brings the preset back.

The files are in `design/presets/`; the format is in [workspaces](../workspaces/README.md).

## Timeline rows

Tools that shape a track over time (volume, pitch, time, filter …) are rows under the track, with
blocks where they act (D192). How to use them: [timeline-tools.md](../timeline-tools.md).

![An open row with its curve bar](../tests/timeline-tools/shots/07-curve-bar.png)

- Closed, a row is a thin ribbon in the tool's colour: enough to see where it acts. One row is open at
  a time.
- A block is handled like a clip: drag to move, `Option` to copy, edges to change the length, `⌘E` to
  split, `0` for on and off.
- A curve is handled like automation: click to add a point, drag, `Option`-drag to bend,
  double-click to delete.
- The value box speaks in real units ("-4.3 dB", "+7 st"), never in 0 to 1.
- The clip is drawn as it sounds after the tools, with the original as an outline.

A new tool that works over time belongs in a row, not in a window of its own.

## Synth Station

One sound in three designs, one click apart (D194). How to use it: [synth-station.md](../synth-station.md).

| Design | Shows | Use it to |
|---|---|---|
| [Page](../tests/synth-station/shots/02-page.png) | Everything, in sections | Build a sound |
| [Patch](../tests/synth-station/shots/15-patch.png) | Boxes and cables | See what goes where |
| [Play](../tests/synth-station/shots/18-play.png) | Eight macros, a pad, a keyboard | Perform and browse |

What it teaches for other large devices:

- Switching the design never changes the sound.
- Drag a source onto a control to connect them. The ring outside a knob is how far it can move, the dot
  on it is where it is now.
- In a small space show fewer sections with tabs, not smaller knobs. The big editor has the room.
- Drawings that are a picture of a setting, not a measurement, are described that way.

## Before a panel is done

- [ ] Its values reset, copy, paste and type.
- [ ] Every control has a name and is at least 12 pt high and wide.
- [ ] It works with the keyboard alone, and `Esc` leaves it.
- [ ] It reads in Classic, Studio Light, Console and Vantage HUD.
- [ ] It holds at 1024 × 640, and next to panels in other looks.
- [ ] Each action is one undo step.
- [ ] You looked at a screenshot of it, over a busy song.

`scripts/usertest_preset_walk.py` goes through the main jobs of each preset, by mouse and by keys;
`scripts/usertest_interface.py` goes through values, looks, colours and menus.
