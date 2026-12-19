# 3DAW showcase

Design renders and screenshots of 3DAW (D161). Every image here is 3DAW's own render: the app runs
offscreen and draws with its own WebGPU renderer. There are no reference images, mock-ups from
other tools, or borrowed art.

## Layout & Look (D191): three options to pick from

The visual sheet for choosing a layout and a look and for setting up each panel. Option A (tabs)
is built as the default. Options B (one sheet) and C (map first) are there to compare. The
options and the open questions are in [layout-look/README.md](layout-look/README.md), and the user
test is in [../tests/layout-look/report.md](../tests/layout-look/report.md).

## Specimen redesign: phase 2, round 2 (every view one click away)

Jorik: "they are all nice, so let's make it easy to access and use any of these views." The user
test drives the real app and reads every edit back (18/18 checks):
[report](../tests/specimen-round2/report.md), shots in `docs/tests/specimen-round2/shots/`.

- **One click away.** Classic, Observatory, Greenhouse and Athanor are all first class:
  - the Lab's header has the looks, the shown look's six screens and Large;
  - right-click in the Lab for the looks, both Athanor journeys, Next look and Large;
  - ⌥⇧⌘Y shows the next look;
  - the ⇧Space palette has "Specimen: Observatory" and the other looks;
  - a new Specimen opens in the look you used last (saved per user).
- **Normal-size panels.** Each screen is drawn at its design size (1040 × 600 pt) and scaled to
  the panel, text included. Bigger panels lay out wider, and Large shows the Lab full size.
- **The racks** are three variants: Observatory a list, Greenhouse a ring around the rack's orb,
  Athanor an inked cabinet. They have more place types: Specimen orbs, samples, kits, loops,
  layers, bounces, and plug-in slots (later). Each place has Mute, Solo, a choke group, Swap,
  a key range, Open and Remove.
- **The Athanor journeys are playable.** The one-scene journey's markers do their steps: hear,
  the genome, the brew, Bottle, Float onto MIDI, and the rack. In the shop counter, each order is
  its own drink: add herbs and Stir toward it, Taste shows how close you are, and Serve bottles it
  and floats it onto a new track.
- **Float onto MIDI is real.** It makes a new MIDI track whose Specimen carries the bottle and
  plays the Specimen's clip, in one undo step. It is in every look's journey and in Athanor's
  bottles.
- **The route depth dial** drags the route's depth (one undo step per drag).
- **Logo options:** three marks per look in `docs/showcase/marks/` (A1–A3 Observatory, B1–B3
  Greenhouse, C1–C3 Athanor), for Jorik to pick.

## Specimen redesign: phase 2, round 1 (the looks edit the real Specimen)

Jorik said go (D164, D165, D179). In this round the approved screens stop being pictures: the
clicks edit the Specimen itself. Each click is one undo step with its own History name, and is
saved and synced like any device edit. The user test drives the real app over MCP and reads every
edit back from the project and the undo history (16/16 checks):
[report](../tests/specimen-phase2/report.md), shots in `docs/tests/specimen-phase2/shots/`.

- **Real now:**
  - gene locks;
  - **routes v2:** 16 route slots of source, gene and depth, applied by the synth per note; a
    Specimen without routes renders bit-identically;
  - **learning a sample:** a deterministic fit of the 12 genes from the clip's analysis;
  - Athanor's herbs, Stir and Empty, which move the genome itself;
  - Bottle, which stores a snapshot slot;
  - D177 J5: "Add a Specimen" with no MIDI track makes one.
- **How to get there:** the classic Lab stays the default. Its look chips open Observatory,
  Greenhouse or Athanor, and "< Classic" goes back.
- **Not yet real:**
  - the rack (its design is still open);
  - the journeys' floating onto MIDI;
  - the map path;
  - the route depth dial (new routes start at +50 %);
  - layouts sized for a small Lab area (they are drawn for a large one).

## Specimen redesign: phase 1c, the rack and the Athanor journey

Jorik's 1b verdict:
- **Good:** A1–A5, B1–B5, C2 and C3. These are unchanged.
- **Needs work:** A6, B6, C5 and C6. These are reworked here.
- **No comment:** C1 and C4. These are unchanged.

Only the changed screens were re-rendered. As before, every render was taken after real clicks
through the UI tree.

| Screen | A Observatory | B Greenhouse | C Athanor |
|---|---|---|---|
| 6 Rack (reworked) | [A6](specimen-1b/A6-rack.jpg) | [B6](specimen-1b/B6-rack.jpg) | [C6](specimen-1b/C6-rack.jpg) |
| 5 Journey: two new options | | | [C5 B · one scene](specimen-1b/C5b-scene.jpg) · [C5 C · the shop counter](specimen-1b/C5c-counter.jpg) · ([C5 A · the station strip](specimen-1b/C5-journey.jpg), unchanged) |

**The rack, in all three looks ("more possible rack items").**
- **More places:** 16 per page, with pages. Page 1 is "Leads & pads", page 2 "Kits & chops",
  page 3 is empty, and a new page appears when fewer than 4 places are free.
- **Place types:**
  - a Specimen orb (a bottle from the Lab, which keeps its genome);
  - a sample (drawn as an orb with its waveform);
  - a kit (four pads in one place);
  - a plug-in slot (a hosted instrument, later);
  - free.
- **Per-place actions:** Mute, Solo, Choke group (–/A/B/C), Swap with next, Key range (one to
  six keys), Open in the Lab, and Remove. Each place shows M/S/choke chips and its keys.
- **The rack's macros:** Grow, Heat, Tone, Space, Drive, Width, Swing and Mix.
- **A key map:** a keyboard showing which keys each place plays.
- **Clicking:** click a free place and the next bottle lands there. Click a page, a place, or an
  action to use it.

**The Athanor journey: two alternatives to the station strip (pick one, or keep A).** On screen
5, the three options and Back / Next are clickable.
- **B · one scene.** One continuous painted scene, followed along a single gold path. The orb
  breathes on its lane of the bench (the timeline). The path rises into the athanor (open the
  Lab), runs through the mortar and cauldron (grind and steer), then the still and the bottles
  (distil and bottle). It splits down onto the Specimen's MIDI clip and across into the rack.
  Each of the six steps is a numbered marker naming its real function.
- **C · the shop counter.** Seen from behind the counter. The back wall's shelves are the tracks,
  the jars on them are the clips in time, and a weighted string is the playhead. The counter is
  the Lab: the ledger (genome), mortar, cauldron, bottles, a bell (render) and the rack cabinet.
  You take a jar down to work on it, and put the bottle back on a shelf at the playhead (a clip
  that plays it) or into the rack. The six steps are notes along the counter's edge.

To reproduce, or render only these screens:

```bash
python3 -I scripts/specimen_showcase.py --only A6,B6,C5,C6
```

## Specimen redesign: phase 1b, all three looks (D164, D165)

All three looks stay in development (D164). Each was reworked from Jorik's feedback on phase 1.
Every screen is a **clickable prototype** running in the real app: each render below was taken
after real clicks through 3DAW's UI tree, with the state read back after each click (42/42
checks). Reply per screen, e.g. "B1 ok, A3 more", or with general notes.

| Screen | A Observatory | B Greenhouse | C Athanor |
|---|---|---|---|
| 1 Genome | [A1](specimen-1b/A1-genome.jpg) | [B1](specimen-1b/B1-genome.jpg) **reworked** | [C1](specimen-1b/C1-genome.jpg) **reworked** |
| 2 Helix | [A2](specimen-1b/A2-helix.jpg) | [B2](specimen-1b/B2-helix.jpg) **reworked** | [C2](specimen-1b/C2-helix.jpg) upgraded |
| 3 Network | [A3](specimen-1b/A3-network.jpg) **reworked** | [B3](specimen-1b/B3-network.jpg) | [C3](specimen-1b/C3-network.jpg) **rune circle** |
| 4 Learn | [A4](specimen-1b/A4-learn.jpg) | [B4](specimen-1b/B4-learn.jpg) | [C4](specimen-1b/C4-learn.jpg) **reworked** |
| 5 Orb journey | [A5](specimen-1b/A5-journey.jpg) | [B5](specimen-1b/B5-journey.jpg) | [C5](specimen-1b/C5-journey.jpg) |
| 6 Rack (new, D165) | [A6](specimen-1b/A6-rack.jpg) | [B6](specimen-1b/B6-rack.jpg) | [C6](specimen-1b/C6-rack.jpg) |

**What you can click, in every look:**
- **Genome:** a gene to read it; its lock.
- **Helix:** a rung, or a branch / note.
- **Network:** a source, then a gene cell to lay or remove a route.
- **Learn:** drop the sample; pick a child (Athanor also has herbs, Grind, Stir, Bottle and
  Empty).
- **Journey:** Back / Next.
- **Rack:** a free place (the next bottle lands there).

The looks share one prototype state, so a lock set in one look shows in the others.

### What changed, per look

- **Observatory.**
  - **A3:** routing is now explained in the UI itself. Numbered callouts sit on the real
    controls: 1 pick a source, 2 tick a gene in the route grid, 3 set depth and curve, 4 the bond
    appears on the ring, with a "what you hear" line. It also has the richer rendering back:
    the coupling chords, band arcs, the 12 branches, sources as orbs, and live routes drawn as
    glowing bonds into the ring.
  - **Everywhere:** gene cards, rungs and branch rows are clickable. The orbs are 3D. The
    journey's frames follow Back / Next, and finished orbs float onto the MIDI clip.
- **Greenhouse** (the Aero lineage; the Frutiger Aero study thread will feed it later).
  - **B1, the seed vault:** every gene is a living 3D glass orb in a gel cup. Its fill is the
    value, a frosted cap is the lock, and bubbles show what mutated. The Specimen's orb has its 12
    branches orbiting it, and a side card reads the picked gene.
  - **B2, the glass helix:** a double helix of glossy glass tubes. Gene orbs ride the rungs, gold
    beads mark the partner, and the 12 branch orbs orbit the tower. Ancestors form a chain of
    orbs.
  - **Elsewhere:** B3's weather and gene orbs lay real routes. B4's fruits are 3D and
    pickable. B5's orb floats in 3D, follows the steps and lands on the clip.
- **Athanor.** As in the previous 1b round: a hand-drawn alchemy shop in ink and watercolour.
  - **C1:** the apothecary shelf with a gene ledger.
  - **C3:** the rune circle with volumetric vials that have cellular automata living in them.
  - **C4:** the brewing loop. The herbs are the 12 branch directions, you grind them, steer the
    brew across a map of the genome toward the learned sample, then bottle the results.

### Shared by all three

- **3D orbs (D165).** The new `OrbLook.sphere` renderer is a ray-traced glass sphere:
  - a Fresnel reflection of the room, two speculars and a rim;
  - a liquid volume under a tilted surface seen from above, so its top and meniscus show;
  - light absorption by depth, diffuse shading and drifting bubbles;
  - a contact shadow and caustic below;
  - the far glass wall tinted by the orb's own colour.

  It draws in body and shell passes, so a real 3D helix sits inside the glass.
- **The rack (D165).** Finished orbs float onto a MIDI clip or a new track, or go into a synth
  rack. The rack always keeps free places for the producer's own samples, and grows a row when
  only two are left. Its MIDI clip has one row per place.
- **Athanor's materials.** Watercolour and paper shader materials, hand-inked strokes, original
  procedural runes, and cellular automata in the vials (D105).

Learning, lineage, routes v2 and the rack are prototype state (tagged NEW where drawn). Phase 2
makes each one a device parameter or project state.

To reproduce:

```bash
python3 -I scripts/specimen_showcase.py
```

## Specimen redesign: phase 1, the three directions (D158, D159)

**Outcome (D164):** all three looks stay in development; phase 1b above reworks them from Jorik's feedback.

Three design directions for the Specimen synth, five screens each. To answer, give a direction and
screen, e.g. **"1B, 2A, 3A, 4C, 5B"** (screen number + direction letter). You can mix directions
per screen, or say "all of B".

| Screen | A Observatory | B Greenhouse | C Athanor |
|---|---|---|---|
| 1 Genome work section | [1A](specimen/A1-genome.png) | [1B](specimen/B1-genome.png) | [1C](specimen/C1-genome.png) |
| 2 DNA helix | [2A](specimen/A2-helix.png) | [2B](specimen/B2-helix.png) | [2C](specimen/C2-helix.png) |
| 3 Gene network | [3A](specimen/A3-network.png) | [3B](specimen/B3-network.png) | [3C](specimen/C3-network.png) |
| 4 Learn a sample | [4A](specimen/A4-learn.png) | [4B](specimen/B4-learn.png) | [4C](specimen/C4-learn.png) |
| 5 Orb journey | [5A](specimen/A5-orb-journey.png) | [5B](specimen/B5-orb-journey.png) | [5C](specimen/C5-orb-journey.png) |

**How these were made.** The renders are prototype panels written in 3DAW's UI code
(`src/ui/specimen_proto*.zig`). They are drawn inside the real Specimen Lab (Alien Studio, ⌘⌥Y) on
a real Specimen with edits: seeds 417 × 2203, Morph 18 %, Mutate 14 %, Atonality 31 %, Grow All
58 %, three DNA edits, Attack and FM Index locked, and both stars on. These come from the real
genome maths:

- gene values;
- seed and partner marks;
- the range each gene reaches across the 12 branches;
- what Mutate moved;
- the gene coupling (the 12 branch directions);
- the key → branch map;
- the spectra, envelope and filter curves.

Learning a sample, lineage and the network v2 routes are not in the synth yet. They are drawn from
deterministic stand-in data, and every such addition carries a **NEW** tag.

These were rendered by the phase-1 version of `scripts/specimen_showcase.py` and the A/B/C
prototype code at commit 63d194b. Phase 1b replaced both. The prototype is gated by
`TDAW_SPECIMEN_PROTO` and never shows otherwise.

### What all three share (the synth side)

- **Everything stays a device parameter or project state.** That includes the gene edits, locks,
  routes, slots and lineage, so undo, automation, save and collab work as today. Old Specimens
  render bit-identically because every new parameter is inert at 0.
- **Network v2 (NEW).** Mod sources: the two stars, plus velocity, key, pressure, mod wheel, an
  envelope follower, the learned contour, per-note random and branch distance. They can reach any
  of the 12 genes, not only Cutoff, FM and Growth. Routing uses 16 fixed route slots evaluated on
  the existing 16-sample control grid, so there is no allocation and it stays realtime-safe. Locks
  block routes. Atonality scales the pitch-like routes.
- **Learn (NEW).** Drop, record, or pick a clip. The Specimen analyses it (pitch, attack, decay,
  brightness, noise, inharmonicity), fits the 12 genes (shown as a match %), then grows a family
  of variations around the fit (locks respected, Atonality sets how far). You compare any two,
  level-matched, then keep one in a snapshot slot, on a new track, or as a replacement. Each keep
  is one undo step.
- **Lineage (NEW).** Plant, breed, learn, mutate and edit are kept as a short history on the
  device, so you can step back to an ancestor.
- **The orb journey (D159).** The orb on the track breathes with the playing state. Its size is
  the level, the ring is Grow All, and the helix twist is Atonality. Opening the orb opens the Lab
  on that device; Esc returns. Results land back on the timeline as a clip that recalls a slot, or
  as rendered audio. Every story step names the real function it performs.

### A · Observatory: the Specimen as an instrument under glass

Dark and precise, with every number on show.

1. **Genome.** Gene cards in the three bands. Each card has its own picture (envelope, LFO shape,
   partials, FM lattice, filter) and a value rail showing the seed, the partner, the branch range,
   the sounding value and the mutation trail. Alongside: a specimen column (gene ring around the
   orb, sliders, snapshots, lineage) and a "what it sounds like" column (cycle, partials,
   envelope, a gene inspector with coupled genes and per-branch values, keys → branches, a
   mutation bar chart).
2. **Helix.** A flat double helix laid across the bench. Strand A is this Specimen, strand B its
   partner. Each rung is one gene, with value beads, lock clamps, edit rings and mutation sparks.
   Ghost helices show the last generations and a lineage rail sits on the left. Below: a 12 × 12
   grid of what each branch does to each gene, and a key map.
3. **Network.** A chord ring of the 12 genes: chord width is the real coupling, and the outer ring
   is the 12 branches. On the right, a routes v2 matrix (source × gene), with one route opened as
   a curve editor.
4. **Learn.** A five-stage pipeline (capture → listen → fit → family → keep), then a family tree
   (sample → F1–F8 → F3.1–F3.5) with an F3 vs F3.2 compare-and-customise panel.
5. **Orb journey.** An arrangement slice with the orb on the Specimen track header, then a
   five-frame storyboard: breathe, open, feed/grow/cross, harvest, back on the timeline.

### B · Greenhouse: the Specimen as a living plant (the Alien Studio's Aero lineage)

Bright lagoon glass, gel keys and orbs.

1. **Genome garden.** Three beds with one plant per gene. Plant height is the value, a glass
   cloche marks a lock, the bulb glows when edited, and pollen marks a mutation. Sliders appear as
   "weather" and snapshots as a seed tray. The spectrum is drawn as a flower.
2. **The vine.** The helix grows up from its roots. Leaves are genes. Tendrils are the 12
   branches, with the fruit at each tip being the note it plays. Roots below the soil are the
   lineage.
3. **Root network.** Weather (the mod sources) feeds roots (the routes) into the gene orbs. Brown
   roots between genes are the coupling. One route is opened with its depth, curve, smooth and
   range.
4. **Feed it a sample.** Taste → it listens → it grows the closest plant. The family fruits
   radially (distance = how different), with F3's own children shown around it. A balance
   compares the sample against F3, and you can shape F3 before keeping it.
5. **Orb journey.** The orb floats above its lane with bubbles rising. A dashed path leads up into
   the greenhouse dome (the Lab), and the fruit drops back onto a lane.

### C · Athanor: the technoalchemist's bench (the D142 sanctuary mood)

Warm obsidian, copper and brass, with 7-segment readouts.

1. **Formula.** Genes are vials on three shelves, with a seg-7 value, seed mark, branch-range
   gauge, wax seal for a lock, etched notch for an edit and embers for a mutation. On the left, a
   crucible with dials: heat = Atonality, time = Grow All, chaos = Mutate, blend = Morph. Snapshots
   are sealed jars. On the right, the recipe card: cycle, partials as LEDs, the written formula
   and a furnace log (lineage).
2. **The ring.** The helix closed into a ring around the crucible (turns = 6 + 6 × Atonality),
   with ancestors as fainter inner rings and the 12 branches as a note dial outside. Rotating the
   ring auditions C…B.
3. **The circuit.** The coupling drawn as a sigil inside the gene ring. Reagent vials (the
   sources) are piped in, and each valve wheel shows a route's depth.
4. **Transmutation.** Pour in → distil (the column fits the genes) → multiply (a rack of
   variation vials, each showing its 12-gene strata) → weigh (a balance comparing sample and F3)
   → seal (into a slot, a new track, or a replacement).
5. **The journey.** The timeline with the orb on its header, then seven stations: kindle, pour,
   distil, multiply, temper, seal, cast. Each is mapped to its real function.
