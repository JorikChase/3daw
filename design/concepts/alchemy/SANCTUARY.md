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
