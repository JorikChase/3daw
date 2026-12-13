# 3DAW showcase

Design renders and screenshots of 3DAW (D161). Every image here is 3DAW's own render: the app runs
offscreen and draws with its own WebGPU renderer. There are no reference images, mock-ups from
other tools, or borrowed art.

## Specimen redesign: phase 1, pick a direction (D158, D159)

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

To reproduce:

```bash
python3 -I scripts/specimen_showcase.py
```

This launches its own offscreen 3DAW. The prototype is gated by `TDAW_SPECIMEN_PROTO` and never
shows otherwise.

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
