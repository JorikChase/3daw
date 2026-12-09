# Playful notes: piano roll and drum machine (D93)

What makes note entry fast in the big three, which game-like feedback holds up over a long
session, and what 3DAW builds from it. This is clean-room (D2/D6/D25), based only on observed
behaviour, manuals and videos. We copy no artwork, layouts or names.

## 1. What the reference editors do well

**FL Studio (piano roll + channel rack)**
- **Placing notes:**
  - One click places a note. Its length is the length of the last note you touched or resized
    (the "ghost brush"), so a run of equal notes is just clicks.
  - Dragging right while placing sets the length in the same gesture.
- **Editing notes:**
  - The right button deletes.
  - Shift-drag duplicates the selection, and so does a key on the selection.
- **Channel rack (step sequencer):**
  - A row of square step buttons per instrument. Click toggles; dragging along a row paints in
    one stroke.
  - The row's pads light up as the playhead passes.
  - Right-click on a row gives "fill each 2/4/8 steps" and "shift left/right". Rotating a row
    is common for variation.
- **Why it's fast:** every operation is one gesture, and the most common length is remembered.

**Live 12 MIDI tools**
- **Transform:** selection-level tools in a panel beside the clip (strum, quantise,
  span/stretch, ornament, recombine, connect, time warp).
- **Generate:** tools that fill the clip from a few parameters (rhythm, seed, arpeggiate), are
  seeded and re-rollable, and output into the clip.
- **Keys:**
  - ⌘D duplicates time.
  - Arrows nudge; Shift+↑/↓ is an octave; ⌥+arrows change length.
  - ⌘J (consolidate) and ⌘R (reverse) act on the selection.
- **Scale and fold:** scale highlighting and fold keep the grid small.
- **Why it's fast:** transforms are named, previewable, undoable as one step, and always apply
  to "the selection or the whole clip".

**Bitwig (note editing)**
- **Expressions:** each note has its own expression lanes, edited in place inside the note.
- **Mouse:**
  - Alt-drag duplicates.
  - The scroll wheel over a note changes its velocity (or another chosen expression).
  - Double-click places or deletes.
- **Selection operators:** a dedicated set (every Nth, random chance, velocity range) and a
  "repeat" knob per note.
- **Inspector:** shows ranges for a multi-selection, and dragging offsets all of them.
- **Why it's fast:** the mouse stays where the note is. Velocity, length and duplication need no
  trip to a side panel.

**Common ground we take:**
- one click with the remembered length;
- drag to stretch while placing;
- alt-drag to duplicate;
- wheel for velocity;
- paint along a row;
- one undo step per gesture;
- named transforms on "the selection, else the clip";
- seeded generators, so a re-roll is reproducible (and collab-safe).

## 2. Game-like feedback that stays pleasant

Feedback should confirm an action, not decorate it. From game UI practice (Nintendo-style "juice",
Material motion, rhythm games):

| Feedback | Use | Keep it from tiring |
|---|---|---|
| Press squash (the button sinks 1–2 px and compresses ~8 %) | mouse-down on a note/pad | under 60 ms, no overshoot |
| Landing pop (a placed note scales 115 % → 100 %) | a note or step placed | ~120 ms critically damped spring, only for notes you placed |
| Hover lift (1 px up, soft shadow) | the target under the pointer | static: no idle motion |
| Velocity as fill/brightness | always | encodes data, so it is never "just decoration" |
| Sound preview on click | placing, selecting, pad hit | the note's own pitch and velocity; released on mouse-up; never on a drag sweep |
| Playback light (pad/step glows when hit) | step sequencer, drum pads | lit for the hit only, decays in ~150 ms |
| Commit particles | none (dropped) | at 120+ notes a minute they read as noise; the landing pop already confirms |

Rules:
- **Reduced motion.** With "Reduce motion" (R9; macOS setting or Motion off) every effect is
  instant. Colour and fill still carry the state.
- **Motion that doesn't carry data stays out.** Nothing moves when you're not acting (no idle
  wobble, no pulsing selection). It's distracting while listening.
- **Cost.** Each effect is a per-note transform of one rounded rect: no shader passes, no
  particles, no extra draws.
- **Colour.** Colour encodes something the user chose: pitch class (chromatic wheel), velocity
  (cool → hot) or the track colour. Selection always wins (outline + brightness).

## 3. What 3DAW builds (D93)

- **Notes and pads as buttons:**
  - Rounded (radius ⅓ of the row height, at most 4 pt), with a raised top-light and a bottom shade.
  - Velocity shows twice: as the fill length inside the note and as brightness.
  - Three colour modes: pitch class / velocity / track (a chip; default pitch class).
  - Hover lifts the note, a press squashes it, and a placed note pops.
  - Step cells and drum pads are the same buttons and light up when playback hits them.
- **Placing and editing:**
  - Click places with the last length; keep dragging to stretch.
  - Alt-drag duplicates.
  - Wheel over a note changes velocity (the selection if the note is selected; ⇧ = fine).
  - Right-click on a note opens the radial note menu (D89).
- **Quick actions** (selection, else clip; one undo step each):
  - Keys: nudge ←/→, transpose ↑/↓ (⇧ = octave), ⌥= double, ⌥- halve, ⌥R reverse,
    ⌥V random velocity.
  - Existing tools: ⌘H humanise, ⌘J legato, ⌘E chop, ⌘R strum.
  - All of them are also in the radial note menu.
- **Drum machine (step sequencer):**
  - Paint by dragging along a row (the first cell decides on or off).
  - Pattern actions on the header: rotate ←/→ (whole pattern), shift row ←/→, fill every
    2/4/8 (row), seeded variation.
  - A "Patterns" toggle opens the preset-list hook for the genre library (D94, `design/patterns`).
- **Every size, from a ~400×300 floating panel to full screen:**
  - Chips collapse into fewer, shorter ones.
  - The tools strip and the lane fold away below set sizes.
  - Step cells keep a 24 pt hit size and page by bar instead of shrinking.
  - Nothing is clipped.
