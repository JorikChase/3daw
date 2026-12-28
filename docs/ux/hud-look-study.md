# HUD look: study and design (D195)

What the menus of near-future games do well, what players complained about, and how that became an
original look for 3DAW: **Vantage HUD** (`design/themes/vantage.json`, `src/ui/station_hud.zig`).
In our own words; no pictures, names or assets from any game.

## What this rests on

Read in full: one published critique of the inventory, map and character menus of a large
near-future role-playing game; its developer's notes on a later accessibility update; one article on
game interfaces that belong to their world; one on science-fiction interfaces in film and products.

Four more sources could not be opened (a heads-up-display analysis, an interface artist's portfolio, a
conference talk page, an audio company's article on interface sound). What is taken from search
summaries of those is marked *(second hand)*.

None of the pages read says much about scan lines, glitch effects or interface sound. Principles on
those three marked **ours** are our judgement, not findings.

## Findings and what we do with them

| Topic | Found | Principle for 3DAW |
|---|---|---|
| Hierarchy | Screens that show everything at once hide what matters; players asked for things in context. Film interfaces are staged so the eye lands on one datum | One bright thing per view: the current choice. All else is quiet until pointed at |
| Place | Tabs that change position between screens break spatial memory; unclear names and deep nesting add to it | A look never moves anything. A test compares every target with the other looks |
| Colour roles | Decoration in the same red as the data competed with it; a dark red map was unreadable and its zones ran together. Another colour kept for important data only worked well. Red already means danger, so it is hard as a main colour *(second hand)* | Every colour has one job. Red is only record and faults. Nothing decorative uses a data colour |
| Frames | Angled frames give such menus their character, but perspective and lens effects cost legibility; players were later given options to remove distortion and decoration | One diagonal cut, always the same two corners, never a tilted or bent panel |
| Scan and glitch | Players could later turn decorative effects off | Scan lines only inside displays, at 5 %; never over text controls. No glitch at all: in an audio tool a flicker looks like a fault (**ours**) |
| Type | Larger text was among the later additions; a fan-made font swap replaced a narrow face with a more legible one *(second hand)*; glow hurts reading *(second hand)* | The app's own text face at its normal sizes, mixed case, no glow, at least 4.5:1 |
| Motion | Markers that always blink distract; reduced camera motion was added later | Nothing moves at rest. Two moves only, both short and both caused by the user |
| Sound | Pointing should be nearly silent, a commit may be heard, an error must differ from a success *(second hand)* | No interface sounds: they would share the speakers with the music. The same three levels are shown instead: brackets (pointing), solid fill (chosen), red (fault) (**ours**) |
| Options | Three colour-blind modes, larger display elements and adjustable subtitles came with updates | Any palette works on this look, light ones too, and motion has its own switch |

## The design

**Shape.** A surface you can work on has its top-right and bottom-left corners cut. Big surfaces have
a thin edge; displays have small corner marks.

**Colour.** Near-black violet ground, near-white text.

| Role | Colour |
|---|---|
| Chosen, and the sound itself | violet `#b9a2ff` |
| Modulation | mint `#4fe8b8` |
| Automation | pink `#ff7ab0` |
| Playing | green `#a9ee62` |
| Warning | amber `#ffc44d` |
| Recording, fault | red `#ff4d5e` |

Colour is never the only sign: modulation also has its own plugs and arcs, a choice is also filled.

**In the Synth Station.**

| Where | Detail | What it tells |
|---|---|---|
| All | Knob scale in 20 steps with the value solid over it | The value, readable at a glance |
| Page, Patch, Play | White brackets around the section under the pointer | Where a scroll, key or paste will act |
| Page | The line under Envelopes, LFOs and Output fills | How far that section is moving the sound now |
| Patch | Cables run square with cut corners, modulation in lanes above its sources | Crossings can be followed with the eye |
| Play | The pad has a scale, a sight and X and Y in numbers | The exact position, without looking away |

**Motion.** Brackets close in (0.12 s), and one line passes down the panel when the design, scene or
sound changes (0.18 s). **Layouts ▸ Motion** has On, Calm and Off, and is kept between sessions; until
it is set, the system's Reduce Motion decides. Off means the end state at once.

## Checked

- Text at 4.5:1 or better on this look with every palette (the D196 test), and no contrast warnings.
- All station targets sit in the same places as in the other looks, in all three designs at two sizes
  (the depth numbers on modulation cables follow the cables).
- Motion ends, and draws nothing with Off or Reduce Motion.
- Pictures of the whole app, of one panel inside another look, and with light colours:
  [docs/tests/hud-look](../tests/hud-look/).

Not checked: with colour-blind viewers or a simulation, and by people using it.
