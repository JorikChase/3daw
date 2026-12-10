# Pattern library (D94)

Genre drum + rhythm patterns ship as ZON files in `design/patterns/` (embedded into every build
through `design/patterns/lib.zig`), parsed by `src/io/patterns.zig`. Users import any `.zon` in
this format and export clips / Drum Rack patterns to it. The list that shows them is hidden by
default and opens only on request (D94).

## The list (UI)

The step sequencer's **Patterns** chip opens the list beside the grid (closed by default; the
grid keeps a bar of steps beside it). `<` / `>` step through the genres, the wheel scrolls the
rows; each row is a button with the pattern's name, A/B/Fill tag, a mini step preview and a play
button.

- **Click** a row (or its play button): audition on the current clip's track (else the selected
  MIDI track) through its instrument, looping at the song tempo; click again, pick another row,
  apply or close the list to stop. Nothing in the project changes.
- **Double-click**: apply to the current MIDI clip; with no clip, a new clip on the selected MIDI
  track after its last clip. One undo step either way.
- **Drag** onto the step grid (current clip), a MIDI clip in the arrangement (that clip), an
  empty spot of a MIDI track's lane (a new clip there) or a Sampler Rack panel (its track's clip).
- Applying replaces the clip's notes in its window with the pattern repeated over the clip (a
  clip shorter than the pattern grows to it). On a track with a Sampler Rack the drums go onto its
  pads by name (below) and the list footer names the pads used; a track with a pitched instrument
  gets the pattern's bass / chords when it has them; otherwise everything plays its GM key.
- **Import…** reads `.zon` pattern files (also dropped onto the open list) as a genre of their
  own; a file that is not a pattern file is refused with the reason. **Export** writes the
  current clip as a one-pattern file (genre "My patterns").

MCP: the list is `patlib` in the UI tree (value: genre, genres, audition state, last message),
rows `patlib.item.<n>` (click / double_click / drag), `patlib.play.<n>`, `patlib.genre_prev`,
`patlib.genre_next`, `patlib.import`, `patlib.export_`. User test: `docs/tests/pattern-library/`.

## File

```zig
.{
    .format = "3daw-patterns",   // required to be this
    .version = 1,                // newer versions are refused
    .genre = "House",
    .about = "one line about the genre",           // optional
    .patterns = .{ PATTERN, … },
}
```

## Pattern

| field | default | meaning |
|---|---|---|
| `.name` | — | unique within the file; `genre/name` addresses it (MCP, ⌘K) |
| `.group` | `""` | patterns of one groove share it (A, B, fill) |
| `.variation` | `.a` | `.a`, `.b` or `.fill` |
| `.tempo` | `.{ 80, 140 }` | suggested BPM range (previews play at the song tempo) |
| `.meter` | `.{ 4, 4 }` | time signature; a pattern is a whole number of its bars |
| `.steps_per_beat` | `4` | grid per quarter note: 4 = 16ths, 2 = 8ths, 3 = 8th triplets, 8 = 32nds |
| `.length` | `16` | steps; every lane has exactly this many |
| `.swing` | `0` | 0 straight … 1 triplet: every second step moves by `swing/3` of a step (even grids) |
| `.tags` | `.{}` | free words for search |
| `.lanes` | `.{}` | drum lanes (below) |
| `.bass`, `.chords` | none | optional pitched rhythms (below) |

## Lane

| field | default | meaning |
|---|---|---|
| `.role` | — | `kick snare clap rim hat open_hat pedal_hat tom_low tom_mid tom_high ride ride_bell crash perc shaker cowbell conga` |
| `.steps` | — | step string (below) |
| `.key` | role's key | play this MIDI key instead |
| `.nudge` | `0` | shift every hit by this many steps (−0.5..0.5); a lazy snare ≈ 0.1 |
| `.micro` | `.{}` | per-step shift in steps, cycled |
| `.chance` | `0.5` | play chance of `?` steps |

## Steps

One character per step; `|` and spaces are only for the eye (beat groups).

| char | meaning |
|---|---|
| `.` | rest |
| `x` | hit, velocity 100 |
| `X` | accent, 127 |
| `o` | soft, 72 |
| `g` | ghost, 40 |
| `?` | hit (100) with the lane's `chance` (decided when applied; the core has no per-note chance yet) |
| `-` | tie: the previous hit lasts one more step (pitched parts, long cymbals) |

## Bass / chords

`.bass = .{ .steps = "x-..x...", .notes = .{ .{0}, .{7} }, .root = 36 }` — each hit plays the
next entry of `notes` (semitones above `root`; several numbers = a chord), cycling.

## Roles → pads

Applying to a track with a Drum Rack maps each role to the pad whose **name** names it (Kick,
BD, 808 → kick; Snare/SD; Clap; Rim; Hat/HH/Closed; Open/OH; Pedal; Low/Mid/High Tom; Ride;
Ride Bell; Crash; Perc/Clave/Block; Shaker/Tamb; Cowbell; Conga/Bongo); then unnamed pads that
sit on the role's General MIDI key; then free unnamed pads in role order. Anything else plays
its GM key (kick 36, rim 37, snare 38, clap 39, low tom 41, hat 42, pedal 44, mid tom 45,
open hat 46, high tom 48, crash 49, ride 51, ride bell 53, cowbell 56, conga 63, shaker 70,
perc 75).

## Export

A MIDI clip exports as one pattern: one lane per key (role from the pad map / GM, else `perc`
with an explicit `.key`), velocities to `X/x/o/g`, off-grid hits kept as `.micro`, long notes
as ties. Export → import → apply gives the same notes (test).

## Shipped library

13 genres, 60 patterns: house, techno, hip-hop (boom-bap), trap (32nd grid), drum & bass,
UK garage / 2-step, reggaeton / dembow, afrobeats (+ amapiano), lo-fi, breakbeat, rock & pop,
jazz (triplet grid, waltz, bossa), odd meters (5/4, 7/8, 6/8, 9/8, 12/8 bell). Written for 3DAW
from common genre knowledge; no copied content.
