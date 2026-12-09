# Alchemy Sanctuary — design pass 2 (D99)

Jorik's direction, round 2: **Concept C, the stepped sanctuary**. An isometric 2.5D landscape:
stone terraces step down to twilight water. In the middle stands an island on pilings with a 3 × 3
diamond grid of modules, ringed by a marble canal. Four corner rooms hold the vial lab, the orb
conservatory with its spiral glass helix, the plug-in storage rack, and the heat · readout · seal
press. The palette is 80 % twilight indigo/teal ground, 15 % hand-crafted silhouettes and 5 %
cyan/magenta + amber focal light. It replaces my round-1 boards as the lead; those stay as
material studies.

Board: [`sanctuary.html`](sanctuary.html) → [`renders/sanctuary.png`](renders/sanctuary.png).
No app code. Style references Jorik used stay private; here the style is described in our own
words (D6): *hand-painted isometric diorama: weathered stone, copper pipework, moss, still water,
warm lamps, small and readable at a glance.*

## 1. Reconcile: what carries over, where I differ

Carried over from round 1 into the sanctuary:
- **The brew loop is the spine**: ingredient → grind → pour → stir → correct → reach a target → seal → recipe.
  The sanctuary is a *place* for that loop. The cauldron + brew map stay at the centre of the 3 × 3 grid.
- **Mapping A (timbre alchemy)** stays the first mapping: ingredients are sounds, grinding is
  processing amount, the map is timbre space with targets, sealing is a bounce + saved chain.
- **Order ↔ chaos poles** (round 1's god/demon) become the canal's two halves: the cool upper half
  carries clean/tonal marbles, the warm lower half driven/noisy ones. They are read as two colours
  of water light, not figures.
- **Pinball feedback language**: lit inserts (the jewel matrix), chrome rails (the canal and the
  helix), a plunger (the seal press) and a dot-matrix readout. Jorik's boards already keep these.
- **The ZON registry** (`3daw.alchemy/1`) now also adds **rooms** and **grid modules** (§4).

Where I differ (briefly):
1. **Isometric as the *only* view is risky for daily work.** Precise editing (automation, chains,
   values) needs flat, axis-aligned surfaces. Proposal: the diorama is the *navigation and play*
   layer; clicking a room or module opens its flat working panel (a D27 area) in place, as a glass
   sheet over the scene. A **"Plain view" toggle** (§3) drops to standard 3DAW areas at any time.
2. **The canal ring should hold *sounds in play*, not decoration.** Every marble is a live voice
   (a specimen, sample or brew). That makes "drag marble" mean something every time (§2).
3. **The 3 × 3 grid replaces the earlier 4 × 2 table.** It is the better shape: a centre module
   with eight neighbours makes adjacency a signal-flow rule (§2.3), and it rotates 45° into the
   diamond without changing the data.
4. **Pre-rendered art is right for the ground and buildings, wrong for state.** Anything showing a
   value (liquid levels, map, readout, lit inserts, marbles) stays live on the GPU (§4).

## 2. Room and object spec

### 2.1 The four rooms

| room | 3DAW function | objects → functions | interactions |
|---|---|---|---|
| **1 Vial lab & mixer** (upper left) | **tracks + mixer** of the brew: each vial = one track / layer (audio, MIDI or specimen) feeding the cauldron | vial = track; liquid level = track gain (live meter as a shimmer); liquid colour = clip/track colour; pipe = routing to the cauldron bus; collar knob = pan; valve = mute; tap = solo | **fill vial** = drop a sample/preset/marble onto it (new layer); drag the level = gain; click a vial = open its track as a flat channel strip + clip; pipes light while signal flows |
| **2 Orb conservatory** (upper right) | **sound sources that grow**: the Alien Studio organism (specimen synth) and sample orbs. The dome is the colony; ripe specimens drop onto the **helix** | each marble = a specimen or sample (an orb in the `Kind.orb` look: colour = timbre, level = loudness); helix = the queue of candidates rolling toward the canal (audition as they pass); dome = the organism editor | **click dome** = open Organism (grow, keep, morph); **drop marble on helix** = audition queue; marble reaching the canal = available ingredient; shake a marble = mutate (Grow) |
| **3 Plug-in storage rack** (lower left) | **device / plug-in library + presets**: every native device and hosted plug-in is a cartridge; `+ module.zon` adds module types | cartridge = device or plug-in (category colour); drawer = preset bank; empty slot = add from ⌘K / Shift+Space | **drag cartridge to a grid cell** = insert that device in the brew chain at that position; drag a preset onto a module = load; double-click = open its full editor (D67) |
| **4 Heat · readout · seal press** (lower right) | **output**: master bus, loudness/spectrum readout, bounce / freeze / export | furnace = master drive/limiter (heat = output level, glow = gain reduction); dot-matrix = spectrum + LUFS + current tier; gauges = peak, phase; **seal press** = bounce | **pull the press lever** = seal = bounce the brew to audio + save the chain preset; the sealed vial slides out onto the canal as a new marble (can be re-used as an ingredient) and into the browser; click DMD = open loudness/analyzer |

### 2.2 The island: 3 × 3 diamond grid (128 pt unit)

Square view (the board rotates it 45° into the diamond, mortar at the top):

```
[ mortar    ] [ knob A          ] [ jewels ]
[ mod       ] [ CAULDRON + MAP  ] [ filter ]
[ heat sink ] [ knob B          ] [ faders ]
```

| cell | default module | 3DAW function | interaction |
|---|---|---|---|
| centre | **cauldron + brew map** | the brew: chain bus; the map shows where the brew heads (timbre descriptors) | stir = scrub the chain in; ladle = dry/wet; hover = audition |
| top / bottom middle | **knobs A / B** | two macros (default: morph A↔B, brew dry/wet) | drag; modulators can be dropped on them (D52) |
| top left | **mortar & pestle** | the grinder: processing amount on the selected ingredient (a device param, D51) | drag the pestle in circles = amount; drop an ingredient to grind it |
| top right | **jewel insert matrix** | 4 × 4 lit pads: pattern / step triggers (D93/D94) or target state lamps | press = trigger; lit = target tier reached |
| left / right middle | **mod / filter** (free slots) | any device cartridge from room 3 | drag in, double-click to edit |
| bottom left | **heat sink** | saturation / drive of the brew | drag = drive; glow = harmonics |
| bottom right | **faders + DMD strip** | sub-mix of the vials | drag faders; strip shows each layer's level |

**Adjacency = signal flow:** a module feeds the cauldron through the cells between them, in
reading order around the ring (mortar → knob A → jewels → filter → faders → knob B → heat sink → mod). Swapping two cells reorders the
chain. Empty cells pass through.

### 2.3 The canal and marbles

- Marbles are **live voices in play**: specimens, samples and sealed brews. They hold their sound
  (preview on hover) and their colour comes from timbre (the Alien Studio orb rule).
- **Drag a marble** along the canal; it snaps into the four **wells**: *Seed* (pours it into the
  cauldron as the next ingredient), *Morph A* and *Morph B* (the two ends of knob A's morph), and
  *Mod* (makes the marble's envelope a modulator for whatever it is dropped on next).
- Cool upper water = clean/tonal, warm lower water = driven/noisy: a marble's speed along the canal
  shows how far it sits toward each pole (decorative, with reduced motion: static).

### 2.4 Verbs (all also MCP actions, D13)

| verb | gesture | DAW effect | undo |
|---|---|---|---|
| fill vial | drop sound on a vial | add a layer/track | one step |
| grind | circle the pestle | set a device param amount | coalesced per drag |
| pour | drop into cauldron / Seed well | append to chain / layer | one step |
| stir | drag the cauldron ladle round / hold | scrub chain mix | coalesced |
| mount | drag cartridge to a cell | insert device | one step |
| morph | marbles in Morph A/B + knob A | parameter morph | coalesced |
| seal | pull the press | bounce + preset save | file op (not undone; the brew stays) |
| plain view | `\` or toolbar toggle | swap to standard areas | view only |

## 3. Responsive (D96) and the plain view

- **1440 × 900, full**: all four rooms visible edge to edge; island centred; the canal is the
  focal ring. Room working panels open as glass sheets over their room's quarter.
- **1024 × 640, wedges** (Jorik's fold): the four rooms fold into 45° corner wedges (icons and a
  lit status only); click or drag a wedge to slide it open over the scene; the island + canal keep
  ~70 % of the window.
- **Small (≤ 900 × 560 or a docked area)**: the scene collapses to a **flat bench**: the 3 × 3 grid
  as a plain square grid with the cauldron/map, the rooms become four tabs along the bottom
  (Vials · Conservatory · Rack · Seal), marbles become a horizontal tray. No isometric art below this
  size; the same modules, ids and hit targets.
- **Plain view toggle** (`\`, a toolbar key, ⌘K "Plain view"): the workspace switches to its plain
  twin preset: Arrangement + Devices (the brew chain as a normal rack) + Mixer (the vials as tracks)
  + Browser (the rack as a library). Same project, nothing converted; toggling back restores the
  sanctuary with the camera where it was.
- Hit targets ≥ 28 pt at every size; labels only on dwell (D96); the isometric scene never scales
  below 0.75 (it switches layout instead).

## 4. Rendering approach for the WebGPU UI

| approach | what | cost | verdict |
|---|---|---|---|
| **A Pre-rendered layered sprites** (painted or baked 2.5D) | ground plate per size class (terraces, water, buildings) + sprite atlas per room/object (idle, hover, pressed, lit) | 1–3 textured quads for the ground + ~150 sprite instances; **≈ 0.1–0.2 ms** GPU at 2×; memory: ground plates 2–4 × 2880 × 1800 RGBA (≈ 20 MB each, BC7 ≈ 5 MB) + atlas ≈ 8–16 MB | **ground + architecture** |
| **B Procedural 2.5D** (our SDF primitives, iso transform) | everything drawn from shapes/plots/orbs in an iso projection | ≈ 1–3 k instances; ≈ 0.4–0.8 ms; zero assets | **all live state**: liquid levels, map, DMD, lit inserts, marbles (Kind.orb), canal water shimmer, pipes' flow |
| **C Real-time 3D meshes** | a 3D scene in the UI pass | new pipeline, depth buffer, assets, lighting | **no** for v1 |

**Pick: A + B layered.** Order per frame: ground plate (A) → room/object sprites (A, state
variant chosen by the model) → live layers (B: orbs, plots, glows) → glass sheet panels (flat
areas) → overlays. Renderer needs: a **texture-array sprite kind** (`Kind.sprite`: atlas index +
uv + tint), sorted by iso depth (y + z); premultiplied as everything else. Assets ship in a theme
package (R14 §5.3 `images`), with a licence per pack.

**Art production:** paint or bake each room as a sprite set on a fixed iso grid (2:1, 128 pt
module unit, 3 elevation levels Z = 0..4 at 24 pt per step). Day/night moods = a second ground
plate; objects stay the same.

### `module.zon`: rooms, objects, categories

```zig
.{
    .schema = "3daw.alchemy/2",
    .rooms = .{
        .{ .id = "vials", .corner = .nw, .label = "Vial lab", .opens = "mixer", .art = "rooms/vials" },
        .{ .id = "conservatory", .corner = .ne, .opens = "organism", .art = "rooms/dome" },
        .{ .id = "rack", .corner = .sw, .opens = "browser.devices", .art = "rooms/rack" },
        .{ .id = "seal", .corner = .se, .opens = "render", .art = "rooms/press" },
    },
    // a grid module: a cell type with art states and a binding to a real 3DAW thing
    .modules = .{
        .{ .id = "mortar", .size = .{ 1, 1 }, .art = "modules/mortar", .states = .{ "idle", "grind" },
           .bind = .{ .kind = .grinder, .param = "amount" } },
        .{ .id = "eq_cartridge", .size = .{ 1, 1 }, .category = "spectral", .art = "modules/cart_teal",
           .bind = .{ .kind = .device, .device = "eq" } },
        .{ .id = "surge", .size = .{ 1, 1 }, .category = "synths", .art = "modules/cart_violet",
           .bind = .{ .kind = .plugin, .format = .clap, .uid = "org.surge-synth-team.surge-xt" } },
    },
    .categories = .{ .{ .id = "spectral", .color = "#3ff0ff" }, .{ .id = "synths", .color = "#b48cff" } },
    // ingredients, grinders, salts, map targets/hazards: as in 3daw.alchemy/1 (layout.html)
}
```

- New **room** = a corner or terrace slot (`.corner` or `.terrace = n`) + art + what it opens. More
  than four rooms: extra rooms become terraces further out, reached by the bridges (the scene
  scrolls), or tabs in small mode.
- New **module** = a cell type; any module with `.bind.kind = .device / .plugin` is a cartridge in
  room 3 automatically.
- Art is optional: without `.art`, a module draws procedurally (B) in the category colour, so mods
  work before anyone paints sprites.

## 5. Questions for Jorik

1. **Isometric everywhere, or isometric to navigate + flat panels to work?** (I recommend the latter.)
2. **The plain-view toggle**: OK as a one-key swap to standard areas for the same project?
3. **Marbles = live voices** (specimens, samples, sealed brews) — yes? And the four wells: Seed,
   Morph A, Morph B, Mod — the right four?
4. **Adjacency = signal flow** on the 3 × 3 grid, or free placement with explicit cables?
5. **Art source**: hand-painted sprites (commissioned or by you), Blender-baked plates, or
   procedural only for v1 (fastest to build, less lush)?
6. **Small windows**: is the flat bench (no isometric below ~900 × 560) acceptable?
7. **Sealing**: bounce to audio + chain preset + a re-usable marble by default — or ask each time?
8. **Name** in the UI: Sanctuary, Alchemy, Laboratory?

---

# Pass 3 — D105 (2026-12-09): hand-drawn realism, no background, simulations

Boards: [`style-vial-slide.html`](style-vial-slide.html) → `renders/style-vial-slide.png` (vial +
cellular automaton, four strains, growth over time, waterslide carrying essences) and
[`style-cauldron-growth.html`](style-cauldron-growth.html) → `renders/style-cauldron-growth.png`
(cauldron module and its states, the shared Aero growth in two skins, where essences come from).
All drawn procedurally, with the automaton, the slide physics and a particle liquid simulated in
the boards themselves.

Numbering (renumbered on main 9b1ead3): D101 = Blender-to-raster plates + 4-channel material
masks; D102 = the unified living sound engine (Alchemy ↔ Alien Studio); D105 = this hand-drawn
sanctuary direction; D107 = 3MAGIC (pass 4 below).

**Style in our words:** hand-painted realism in the manner of classic point-and-click adventure
art. Solid shapes built from visible brush dabs, a confident inked outline, warm bounce light,
real materials (machined bronze, thick lab glass, riveted copper), and **no scenery**: every
item stands on the DAW's plain surface. Colour lives inside things: the automaton in the vials,
the water in the slides, the essences and the cauldron liquid, all on one **rainbow ramp**.

**Rainbow ramp (assumption):** "the rainbow gradient graphics from the 3die scheme" read as the
spectral waveform ramp (D28 `spectrum`: red · amber · yellow · green · cyan · violet · pink) as
it glows on 3die's black. It is used wherever a colour means frequency or age: automaton age,
essence cores (spectral centroid), liquid depth, slide caustics and a thin dispersion fringe on
glass edges. To confirm with Jorik (question 9).

## The 8 earlier questions after D101

| # | question | status |
|---|---|---|
| 1 | isometric everywhere vs navigate + flat panels | **answered in part**: no background, only panels and controls at a 12–18° orthographic tilt (D101, D105). The diorama scenery is gone; the room/grid *layout* stays. Still open: precise editing on flat glass sheets (I still recommend it) |
| 2 | one-key plain-view swap | open |
| 3 | marbles = live voices, the four wells | **answered in part**: essences ride waterslides in sequence through the whole layout, and are synthesized from objects, modules, vial mixtures or the Aero growth (one data type, style board 2; D105). The wells are still open |
| 4 | grid adjacency = signal flow vs cables | open (the slides now give a visible order; adjacency can follow the slide order) |
| 5 | art source | **answered**: concept sketch → Blender (orthographic tilt) → pre-rendered plates + sprite atlases with 4-channel masks (D101), painted in the hand-drawn style (D105). Tension to resolve: Blender renders look 3-D-rendered unless shaded and overpainted to look painted, see question 10 |
| 6 | flat bench below ~900 × 560 | open, but simpler now: no background to drop, only the objects to re-pack |
| 7 | seal default | open |
| 8 | name | open |

New questions:
9. Is the rainbow ramp above the gradient you meant from 3die (the spectral waveform colours), or a different one (please point at the screen)?
10. Painted look from Blender: (a) non-photoreal shading in Blender (brush-textured materials, ink lines), (b) render, then hand-overpaint the plates, or (c) paint the sprites directly from the sketch (no Blender)?
11. Aero growth liquid: 2-D (the boards: particle liquid in a sphere, cheapest, reads well) or 3-D raymarched like the audio-tools sphere (richer, about 2× the cost)?
12. Should the vial automata follow the track's audio live (level → growth, transients → seeds), or play an idle animation that only reacts to start/stop?

## Technical notes: running it cheaply in the WebGPU UI

**Frame budget for the workspace:** ≤ 2 ms GPU and ≤ 0.5 ms CPU per frame at 2× on M1. Simulations
tick at 30 Hz, decoupled from the 120 Hz render. They pause when the workspace is hidden, the
window is unfocused or the audio CPU is high. Reduced motion freezes them (state changes still
show). D101 also holds: the atlases and sim buffers load only while the workspace is active, so
the other workspaces pay 0 ms and 0 MB.

| system | where it runs | data | cost |
|---|---|---|---|
| **Vial automata** | **CPU** in v1: 4–8 vials × 32 × 96 cells = ≤ 25 k cells, one u8 per cell, stepped at 15–30 Hz | upload an R8 texture per vial when it changes; drawn in the vial sprite's *liquid interior* mask channel with the rainbow ramp LUT (existing ramp texture) | CPU ≈ 0.05 ms per step; GPU = one textured quad per vial. Compute-shader version later (ping-pong R8, one dispatch) if grids grow |
| **Waterslide** | **CPU**: essences are 1-D bodies on a precomputed arc-length spline (v ← v + (g·slope + push)·dt − drag·v·dt, min spacing, gates as holds); ≤ 64 essences | positions → instances (Kind.orb with a rainbow core); water = a scrolling flow-noise texture in the slide sprite's liquid mask; 6–10 splash particles at drops | CPU < 0.02 ms; GPU ≈ 0.05 ms |
| **Liquid (growth)** | **GPU compute** (position-based fluid, 1–4 k particles, uniform-grid neighbour search, 2 solver iterations) at 30 Hz; **CPU fallback** with ~200 particles | particles → a 256² density splat texture → shaded in a fragment pass: metaball edge, refraction offset, rainbow by depth, specular from a fake sphere normal (as Kind.orb) | GPU ≈ 0.2–0.4 ms; CPU fallback ≈ 0.2 ms |
| **Growth (stems, buds)** | CPU: a small branching skeleton (≤ 200 segments) grown by the organism model; springs on buds | segments → AA lines (Kind.plot / segment) + bud orbs | negligible |
| **Painted objects** | GPU: sprites from the atlas with 4-channel masks (emissive, heat, liquid interior, bevel) per D101 | one `Kind.sprite` instance per object state | ≈ 0.1–0.2 ms total |

Renderer additions: `Kind.sprite` (texture array + uv + tint + mask channels); a **compute
pipeline** (Dawn supports it; first compute use in 3DAW) for the liquid, optional for the
automata; one more texture binding for per-workspace atlases.

## The shared growth component (Alien Studio ↔ Alchemy)

One component in `src/ui/growth/`, rendered by both workspaces with a skin:

```
growth/
  model.zig     GrowthModel: the colony = the organism (Alien Studio specimens, genomes,
                lineage) + a skeleton of stems and buds (one bud per specimen) + liquid state
  liquid.zig    particle liquid: params (count, viscosity, fill), step(dt) on GPU or CPU
  sim_gpu.zig   compute pipeline + density splat (falls back to CPU when unavailable)
  view.zig      draw(e, rect, skin, clock): sphere glass, liquid pass, stems, bud orbs,
                hit nodes (`growth.bud.<id>`), MCP ids
  skin.zig      Skin { glass, rim, base, light, palette ramp } — `aero` (Alien Studio:
                Aero glass, sky light) and `painted` (Alchemy: bronze ring, ink outline)
```

- **One model, two places.** The Alien Studio organism area and the Alchemy conservatory both
  attach to the same `GrowthModel` of a given instrument. Growing in one shows in the other;
  it is saved once, with the organism (project + CRDT, the open item from Alien Studio phase 2).
- **Audio in:** the model reads the instrument's meter and fingerprint to drive the liquid
  (level → agitation, transients → bubbles, centroid → hue) and bud ripeness.
- **Essence out:** a ripe bud emits an `Essence` (sound + fingerprint + map vector + provenance),
  the type every Alchemy station accepts (style board 2).
- **Budget-aware:** `view.draw` picks the CPU or GPU liquid and the particle count from the
  workspace's budget, and freezes under Reduced motion.


---

# Pass 4 — D107: 3MAGIC (2026-12-09)

D107 settles: the name **3MAGIC**; **isometric everywhere**, editing on the drawn objects (no flat
panels — supersedes my flat-sheet recommendation); **free module placement + cables**, with the grid
filling all unused area in the centre; a **waterway that is not square**, outlines the grid and is
steered (dams/gates, or drag input → output); the **whole scene pixelated**, at the reference
top-down action game's pixel size or finer; the closest visual match is a moody, layered, finely
pixelated environment style (described here in our own words); art = Blender-baked plates until
hand-made sprites exist, after an in-house style test.

Boards:
- [`3magic-pixel.html`](3magic-pixel.html) → `renders/3magic-pixel.png`: the in-house pixel style
  test — a vignette (vial + automaton, waterway bend + gate, a freely placed module + cable,
  essence marbles) at 1×, 3× and a 4× crop, six animation frames, the material ramps, and the
  light/depth-layer approach. Drawn by a small procedural pixel renderer (`src/pixel.js`): material
  + light level per pixel → shade from the material's ramp, Bayer-dithered, point lights graded
  toward their hue, emissive pixels for automaton cells and marble cores, a fog bank and hazy
  pilings for depth.
- [`3magic-layout.html`](3magic-layout.html) → `renders/3magic-layout.png`: the island plan
  (free modules, the grid filling the rest, the waterway hugging it, inputs/outputs, gates), the
  four steering gestures, cables in isometric, editing on objects (direct, close-up zoom,
  readouts), the Blender → pixel plate pipeline and the in-renderer composition.

**Style in our own words:** finely pixelated, moody and layered. Industrial stone and iron,
reclaimed by moss and rust. A limited palette per material, graded by coloured light from the
things that live in the scene (automata, embers, water). Atmosphere comes from fog and haze
between depth layers, and small living details (drips, dust, vines, creatures) animate at a slow
cadence.

**Pixel scale:** the whole scene composes at ≈ 640 × 400 art pixels for 1440 × 900 pt, integer
upscaled (≈ 2.25 pt per art pixel on a 2× display), at or finer than the reference; option: ≈ 960
× 600 for finer pixels at higher art cost (layout board, question 2).

**Tension to confirm:** D105 says no background; D107 asks for heavy atmosphere and depth layers.
The style test makes atmosphere only from the objects' own layers and fog (no scenery behind).

Open questions (layout board): atmosphere vs no background; pixel density; close-up zoom for
secondary controls; the list of waterway outputs; split gates; cable types.
