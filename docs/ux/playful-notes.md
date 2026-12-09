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

## 4. Built (2026-12-09)

- **Painter.** `src/ui/note_btn.zig` draws notes, step cells and Drum Rack pads. Colour modes are
  pitch class (default), velocity and track. The colour chip in the tools strip or the note menu
  cycles them.
- **Motion.** The landing pop and press squash only run when the animation clock allows. With
  Motion off, macOS Reduce motion, or a headless view they are instant.
- **Rows.** Notes default to 16 pt rows (was 10).
- **Piano roll:**
  - Draw-and-stretch makes one undo step with the placement, and the stretched length becomes
    the next click's length.
  - Alt-drag duplicates, with ghost copies shown while dragging.
  - The wheel over a note sets velocity (⇧ = fine).
  - Right-click a note for the radial note menu (D89). It holds 14 actions; the default panel
    menu gains a "Note actions" level and the colour mode.
- **Keys (Live where Live has a key, for `claude/live-workflow`):**
  - ⌘D duplicate, ⌘E split/chop, ⌘J join (legato moved to ⌥J), B draw/select toggle.
  - Arrows nudge; ⇧/⌘ + ↑/↓ move an octave; ⌘1/⌘2 grid finer/coarser; ⌘4 snap toggle.
  - ⌥= double, ⌥- halve, ⌥R reverse, ⌥I invert, ⌥V random velocity.
  - ⌘L stays the global loop toggle.
  - These live in the piano roll's own key handler, which only takes keys while it has focus. The
    workspace keymap in `workspace.zig` is unchanged, so nothing clashes with the arrangement
    keys.
- **Commands** (MCP `notes_transform`, `pattern_edit`; both in the two-peer collab fuzz):
  - `transform_notes`: reverse, double, halve, rand_velocity, invert.
  - `pattern_edit`: rotate, shift_row, fill_row, variation, clear_row.
  - Each is one undo step, seeded where random.
- **Step sequencer:**
  - Cells, chips and row labels are at least 24 pt; past what fits, the grid pages by beat and
    scrolls rows (Prev/Next, Up/Down).
  - Drag to paint. Clicking a row label selects the row that the row actions act on.
  - Pattern chips: Rotate «/», Row </>, fill 1/2 1/4 1/8, Clear, Variation.
  - The step under the playhead lights its hit.
  - On a drum-rack track the rows are the pads, first pad first, labelled with the pad names.
- **Pattern library hook (D94):** the "Patterns" chip opens a side list, filled by
  `pattern_ui.library()` and applied by `pattern_ui.applyPreset(v, p, clip, k)`. Both are empty
  stubs for `claude/pattern-library`, which loads `design/patterns/*.zon`.
- **Responsive piano roll:**
  - The title-row chips step down at 900 and 620 pt wide.
  - The tools strip keeps Fold, Quantize, Colour and Lane below 560 pt; the other tools move to
  the radial menu and ⌥ keys.
  - The tools strip folds away below 220 pt high and the lane below 260 pt.
  - Tested at 400 × 200 and 400 × 300.
- **Glass looks:** the step grid gets a calm, near-opaque ground in Alien Studio, so a floating
  channel rack stays legible.
- **Screenshots:** `docs/ux/shots/playful-notes/` (960×600, 1440×900, 1920×1200 × Classic,
  Alien Studio; piano roll and step sequencer).

### Assumptions (to confirm)

- **A-P1** D93 is the decision that allows the press squash and the landing pop in the piano roll
  and drum machine (D36 exception, like D65). They follow the existing Motion setting.
- **A-P2** ⌘J follows Live (join). Legato is ⌥J, and the old ⌘J legato is gone.
- **A-P3** The title-row chips keep the shared panel title height. Only the tools strip and the
  step sequencer guarantee 24 pt targets.

### Gaps

- Notes have no 24 pt minimum: their hit height is the row height (zoom). The 16 pt default
  helps, and ⌘+wheel zooms.
- No commit particles (dropped on purpose, §2).
- 3die, Console and the other looks are not in this screenshot set (only Classic and Alien
  Studio, as asked). The painter takes each look's corner shape.
