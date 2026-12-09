# R23 — RollerCoaster Tycoon 1 building model for 3MAGIC

**Ask (Jorik):** study RCT1's base building mechanics and controls and its buffer structures, and
replicate them so 3MAGIC (the isometric alchemy workspace: D99, D101–D107) builds the way RCT1
does and runs as cheaply.

**Clean-room (D6):** everything here comes from reading **OpenRCT2** source (GPL-3.0, a sparse
shallow clone in the session scratchpad, not committed) and from general public knowledge of the
games. No RCT1/RCT2 binary was decompiled or disassembled, and no original asset, sprite, sound or
name goes into the product. "RCT", "OpenRCT2" and the game titles appear only in this research doc,
never in UI strings, ids or file names that ship.

Prototype: [`experiments/R23-rct-building/`](../../experiments/R23-rct-building/) (headless Zig,
12 tests, benchmark). Raw benchmark output:
[`results/bench-m-series.txt`](../../experiments/R23-rct-building/results/bench-m-series.txt).

---

## 0. Summary

1. **The core idea is small and worth copying exactly.** The world is a 2-D grid of tiles. Each
   tile owns one contiguous **run** of fixed-size elements in a single global pool, sorted by
   height. The first element is always the ground surface, and the last carries a `last` bit. Every
   element is just `type · flags · base height · clearance height · payload`. One test (height
   interval overlap plus a 4-bit quadrant mask) settles every placement. There is no per-object
   allocation, no scene graph and no spatial index beyond `first[tile]`.
2. **Sizes:** in the originals an element was **8 bytes**. RCT1 used a 49,152-element pool (384 KiB)
   for a 128×128 map, and RCT2 used 196,608 elements (1.5 MiB) for 256×256. OpenRCT2 widened elements
   to 16 bytes. Our prototype uses 16 B: a 128×128 map with 4 elements per tile is **2.1 MiB in
   total**, including a twin pool used for compaction and the flood-fill scratch.
3. **Drawing:** the original painter walks the visible tiles one screen column at a time. Each
   element's paint routine emits sprites with 3-D bounding boxes, which are bucketed by diagonal
   ("quadrant") and topologically sorted by box overlap. The sprites are palette-indexed RLE images,
   blitted only into **dirty screen blocks**. Scrolling copies pixels and repaints only the strip
   that comes into view, zoom uses pre-shrunk sprites, and recolouring and water animation are done
   by palette remaps and palette cycling rather than by redrawing pixels.
4. **For 3MAGIC we keep the data model 1:1.** Modules are small-scenery elements with quarter, half
   or full-tile footprints. The waterway is path-like `channel` elements with auto-join edges, and
   dams are edge elements like walls. Cables are path-like connectors; vials and rooms are multi-tile
   large-scenery pieces. Raising and lowering land and water use RCT's levelling rules. **Rendering
   goes to the GPU instead of a CPU blitter:** instanced palette-indexed sprites submitted in
   diagonal back-to-front order, so no sort is needed. The static scene is cached in a pixel-art
   render target that is redrawn only inside dirty rectangles, and animated things (water, essences,
   glow) go on a per-frame overlay.
5. **Performance is a non-issue at 3MAGIC's scale.** The real grid is tens of tiles across. Even at
   128×128 on an M3 Pro: a clearance query takes ≈ 11 ns, placing a module ≈ 24 ns, a 5×5 land
   raise ≈ 0.4 µs, a ghost-preview cycle ≈ 0.44 µs, and emitting the whole map back-to-front
   ≈ 0.11 ms (30k instances). An idle scene costs ≈ 0 ms of GPU time, and a placement redraws one
   8×8-tile chunk.

---

## 1. Sources

All OpenRCT2 file paths are relative to `src/openrct2/` at the `develop` HEAD of 2026-12-09.

| topic | files read |
|---|---|
| element layout | `world/tile_element/TileElementBase.h`, `TileElementType.h`, `SurfaceElement.h`, `PathElement.h`, `TrackElement.h`, `SmallSceneryElement.h`, `LargeSceneryElement.h`, `WallElement.h`, `EntranceElement.h`, `BannerElement.h`, `Slope.h`; legacy 8-byte layout in `rct12/RCT12.h` |
| limits | `world/MapLimits.h`, `rct1/Limits.h`, `rct2/Limits.h` |
| storage | `world/Map.cpp` (`TileElementInsert`, `AllocateTileElements`, `ReorganiseTileElements`), `world/TilePointerIndex.hpp` |
| clearance | `world/ConstructionClearance.cpp` (`MapCanConstructWithClearAt`) |
| terrain | `actions/terraform/Land{Raise,Lower,SetHeight,Smooth}Action.cpp`, `Water*Action.cpp`, `world/SurfaceData.cpp` (raise-style table) |
| paths | `world/Footpath.cpp` (`FootpathConnectEdges`, `FootpathConnectCorners`, queue chaining), `actions/footpath/*` |
| painter | `paint/Paint.h`, `paint/Paint.cpp` (session generate, quadrant bucketing, bbox sort, draw) |
| drawing | `interface/Viewport.cpp` (`ViewportRender` columns, `ViewportShiftPixels`, `Translate3DTo2DWithZ`), `drawing/InvalidationGrid.*`, `drawing/X8DrawingEngine.cpp`, `drawing/G1Element.h`, `interface/ZoomLevel.h` |
| controls | `openrct2-ui/input/Shortcuts.cpp` (default bindings), `openrct2-ui/windows/{Land,Water,Footpath,Scenery,ClearScenery,RideConstruction}.cpp` |

**Licence and reuse.** OpenRCT2 is GPL-3.0. GPLv3 §13 explicitly allows combining GPLv3 code with
AGPLv3 code (D4), so copying OpenRCT2 code into 3DAW is legally possible.
**Recommendation: reuse nothing verbatim.** The prototype re-derives everything in our own idiom:
for example, the 9×32 raise-style lookup table becomes a generic corner-height model with
`encodeCorners`. The only pieces that would be tempting to port are the four `CheckBoundingBox`
predicates and the quadrant sort in `paint/Paint.cpp`, and only if we ever need RCT-grade arbitrary
bounding-box sorting (§5.3). If we port anything, keep the file's GPL header (`Copyright (c)
2014-2026 OpenRCT2 developers`) on the ported Zig file and add a line to `THIRD_PARTY.md` (or the
repo's notices file) naming OpenRCT2, GPL-3.0 and the file.

---

## 2. Mechanics and controls catalogue

Labels: **[1]** = in RCT1, **[2]** = added in RCT2, **[O]** = OpenRCT2-only. Unlabelled rows are
common to all of them.

### 2.1 World, heights, coordinates

| concept | how it works | numbers |
|---|---|---|
| tile grid | square tiles; every map position is a tile plus a height | RCT1 map 128×128 (incl. border), RCT2 256×256, OpenRCT2 up to 1001×1001 |
| world units | x/y in "coords", 32 per tile; z in coords, 8 per **height unit** | `kCoordsXYStep = 32`, `kCoordsZStep = 8` |
| projection | 2:1 dimetric: `sx = y − x`, `sy = (x + y)/2 − z` (after rotation) | one tile = 64×32 px, one height unit = 8 px at zoom 0 |
| height unit | element `baseHeight` and `clearanceHeight` are u8 units | land range 2..254 units |
| land and water step | land and water move in steps of **2 units** (16 coords, 16 px) | `kLandHeightStep = kWaterHeightStep = 16` coords |
| surface slope | 4 corner bits (N, E, S, W raised one step) plus a *steep diagonal* bit (3 corners up, the corner opposite the low one up two steps) | 15 gentle shapes + flat + 4 steep = 19 legal tile shapes |
| quadrants | each element covers some of 4 quarter-tiles (lower nibble of `flags`) | small scenery: 1, 2 or 4 quarters |
| directions | 2 bits; edges and rotations share the same numbering | 0..3 |

### 2.2 Land and water tools

| action | behaviour | controls |
|---|---|---|
| raise/lower area | the land tool selects an N×N square. **Raise lifts only the tiles at the selection's lowest corner height** by one step, and lower drops only the highest, so repeated clicks level an area into a plateau or pit instead of shifting all of it | click the raise or lower button in the tool; or click and **drag the mouse up or down** on the map, where each step of vertical drag is one raise or lower |
| tool size | − / + buttons in the window, or type a value into the size preview | RCT1: small square sizes; OpenRCT2 goes far larger |
| corner/edge editing | with a size-1 tool, the cursor highlights the **corner or edge nearest the mouse**; raising one corner turns a flat tile into a slope, then a steep slope; neighbouring corners follow as needed | same drag gesture |
| mountain tool **[O]** | raise or lower with smoothing of the surrounding ring (the `LandSmoothAction` rows/corners) | tool toggle |
| clearance | changing land fails if the new surface would cut through a built element (paths, track, scenery). Scenery is cleared for a cost in some cases | the error tooltip names the obstruction |
| water raise/lower | water is a level on the **surface element** (not a separate element). Raise lifts the lowest water level in the selection by one step, or floods dry ground; lower drops the highest. Water below the ground disappears | same window pattern and drag gesture as land |
| clear (bulldoze) scenery | area tool that removes small scenery, large scenery and footpaths (filterable **[2]**) and shows the refund or cost | **B** opens it in OpenRCT2 |
| land rights | ownership bits on the surface; building is only allowed where the park owns the land | — |

### 2.3 Footpaths and queues

| aspect | behaviour |
|---|---|
| placement | **[1]** construction window with a direction arrow and a slope selector (down, flat, up), plus a "build" button that lays the next tile in that direction (piece-by-piece, like track). There is also a **direct placement** mode: click on the map to place a tile at the ground or cursor height |
| drag | **[2]/[O]** click and drag to lay a straight run or an area of paths; OpenRCT2 adds the `FootpathLayoutPlace` and `FootpathDragSlope` helpers |
| slopes | a sloped path occupies one tile and rises one step along its direction. It joins only along the slope (bottom edge at `base`, top edge at `base + 1 step`), never sideways |
| auto-join | after placement, `FootpathConnectEdges` checks all 4 neighbours for a path whose edge height matches, then sets edge bits on **both** elements. `FootpathConnectCorners` sets the 4 corner bits of a flat 2×2 block, which is how wide plazas are drawn |
| edges byte | `edgesAndCorners`: low nibble = connected edges, high nibble = filled corners. The sprite variant is picked from this byte |
| queues | queue tiles join **at most 2 neighbours** so they always form a single line. They prefer the ride entrance, and the line is chained to its ride (`FootpathChainRideQueue`); the queue banner points along the line |
| additions | benches, bins and lamps sit *on* the path element itself (an `additions` index), not as separate elements |
| removal | remove the element and clear the neighbours' edge bits pointing back at it |

### 2.4 Ride and track construction (piece-by-piece window)

| control | function | default key **[O]** |
|---|---|---|
| curve buttons | left/right: small, medium, large; straight | NumPad 4 / 6, NumPad 5 = straight |
| slope buttons | steep down, down, level, up, steep up (vertical on some types) | NumPad 2 / 8 |
| banking | left / none / right | NumPad 1 / 3 |
| chain lift toggle | adds a lift to the next piece | NumPad + |
| special-pieces dropdown | loops, brakes, boosters, s-bends, helices… per ride type | — |
| previous/next arrows | move the construction cursor back or forward along the existing track to insert or replace pieces | NumPad 7 / 9 |
| build | place the previewed piece; the cursor advances to its end | NumPad 0 |
| demolish | remove the piece at the cursor | NumPad − |
| entrance/exit | after placing the station, select *entrance* or *exit*; the ghost snaps to the station's sides | — |
| first piece | the first piece is placed by clicking on the map (ghost follows the mouse), then the window takes over | rotate: **Z** |

How a piece fits the data model: a piece that spans *n* tiles is written as *n* `TrackElement`s, one
per tile. Each records the piece type and its **sequence index** inside the piece, so every tile
remains self-contained for clearance checks and painting. The track-piece definition (a static
table) lists, for each sequence, the tile offset, height and quadrant mask. A **ghost** of the next
piece is always shown, together with its cost, before *build* is pressed.

### 2.5 Scenery placement

| aspect | behaviour |
|---|---|
| footprint | small scenery is a **quarter**, **half** (two quarters along one side) or **full** tile; the quarter-tile variant snaps to the quarter under the cursor. Large scenery is a multi-tile footprint list from its object definition, written as one element per tile with a sequence index. Walls/fences sit on a tile **edge** |
| rotation | the rotate button in the window or **Z**; it rotates the ghost by 90° |
| height | defaults to the ground under the cursor. **Shift + vertical mouse move** raises or lowers the placement height in steps. **Ctrl** locks the height to the element under the cursor so you can build on top of things or at a matched height **[2]/[O]** |
| clearance | quadrant + height-interval test against every element on the tile; trees are allowed above the height limit |
| ghost and cost | a translucent ghost follows the mouse and the cost is shown before you click. Invalid placements show no ghost (or a red one **[O]**) and an error tooltip naming the obstruction on click |
| repaint | the eyedropper and paint mode **[O]** recolour placed scenery (3 remap colours) |
| scatter/cluster **[O]** | place several items at once in an area |

### 2.6 View

| feature | behaviour | default key **[O]** |
|---|---|---|
| rotate view | 4 fixed views (90° steps); everything is drawn from 4 pre-rendered angles | Enter / Shift+Enter (mouse buttons 4/5) |
| zoom | **[1]** 3 levels (1×, ½, ¼), OpenRCT2 adds ⅛ and zoom-in levels; each level halves detail using pre-shrunk sprite variants | PageUp / PageDown, wheel |
| scroll | edge scroll, arrow keys, right-drag | arrows |
| underground view | cuts the surface away so underground track and paths show | **1** |
| transparent water | **[2]** see under water | **2** |
| hide base land / vertical faces | **[2]/[O]** | **H** / **V** |
| see-through rides, scenery, paths **[O]** | draw those classes translucent or hide them | **3**, **4**, … |
| height markers | numbers on land, track or paths showing the height | **8** / **9** / **0** |
| gridlines | tile grid overlay | **7** |
| view clipping **[O]** | hide everything above a height and/or outside a rectangle, so you can work in dense builds | clipping window |

### 2.7 Construction feedback (shared by every tool)

| mechanism | implementation |
|---|---|
| query → execute | every build action is a *game action* with `Query()` (no mutation: cost, error, clearance result) and `Execute()`. The UI calls Query on hover to show the ghost and cost, and Execute on click. In multiplayer the same action object is what gets sent over the network |
| ghost | the action executes with the **ghost flag**: a real element with `flags |= GHOST`, ignored by clearance, removed and re-placed on every mouse move, and drawn through a translucent palette remap |
| error | Query returns a status plus a string naming the obstruction (*"X in the way"*, *"Can't build partly above and partly below water"*, *"Off edge of map"*) |
| bulldozer | the clear tool or per-object remove; the refund is shown in Query |
| undo | **none in RCT1**. OpenRCT2 has no general undo either. **We need undo** (3DAW's CRDT model gives it to us; §6.4) |

### 2.8 Keyboard and mouse map (OpenRCT2 defaults; RCT1 had a subset)

| key / gesture | function |
|---|---|
| **F1** land, **F2** water, **F3** scenery, **F4** footpaths, **F5** new ride, **B** clear scenery | open the tool window |
| **Z** | rotate the object being placed |
| **Esc** | cancel construction / drop the tool |
| **Enter**, **Shift+Enter** | rotate view clockwise / anticlockwise |
| **PageUp / PageDown**, wheel | zoom out / in |
| arrows, right-drag, screen edge | scroll |
| **1**–**9**, **0**, **H**, **V**, **I** | view toggles (underground, water, rides, scenery, supports, guests, gridlines, height markers, base land, vertical faces, path issues) |
| NumPad 0–9, + − | track construction (§2.4) |
| LMB | place (Execute) / select |
| LMB drag up/down | land, water and mountain tools: raise or lower by steps |
| LMB drag | paths **[2]/[O]**, land rights, clear area: extend the selection rectangle |
| **Shift** + mouse vertical | adjust scenery placement height |
| **Ctrl** + hover | lock placement height to the hovered element |
| **Backspace**, **Shift+Backspace** | close the top window / all windows |

---

## 3. Data structures

### 3.1 The element

| field | original 8 B (RCT1/RCT2) | OpenRCT2 16 B | meaning |
|---|---|---|---|
| `type` | byte 0: type in bits 2–5, direction in bits 0–1, bits 6–7 per type | byte 0: `0b00TTTT DD` | 8 types: surface, path, track, small scenery, entrance, wall, large scenery, banner |
| `flags` | byte 1: low nibble = occupied quadrants; bit 4 ghost, bit 5 invisible (OpenRCT2), **bit 7 = last element on tile** | same | |
| `baseHeight` | byte 2 | byte 2 | bottom, units |
| `clearanceHeight` | byte 3 | byte 3 | top (exclusive), units |
| payload | bytes 4–7 | `owner` byte 4, bytes 5–15 | per type, below |

Payloads (OpenRCT2 16 B form; the 8 B originals packed the same information into 4 bytes):

| type | payload |
|---|---|
| surface | slope (5 bits + edge style), water height, grass length, ownership, surface style, edge style |
| path | surface object, railings object, addition (bench/lamp/bin), `edgesAndCorners`, slope direction + sloped flag, queue flag, ride index (queues), addition status |
| track | track piece type, **sequence index**, colour scheme, station index, brake speed / photo bits, ride index |
| small scenery | object index, age, 3 colours; quadrant and rotation are in the base bytes |
| large scenery | object index, **sequence index**, 3 colours (and a banner index for signs) |
| wall | object index, slope, colours, banner index, animation frame; the **edge** is the direction |
| entrance | entrance type, sequence, station, path type, ride index |
| banner | banner index, edge position, allowed edges |

### 3.2 The pool and the tile index

| item | RCT1 | RCT2 | OpenRCT2 |
|---|---|---|---|
| element size | 8 B | 8 B | 16 B |
| pool | `0xC000` = 49,152 el. = **384 KiB** | `0x30000` = 196,608 el. = **1.5 MiB** | `std::vector`, grows by doubling; cap ≈ 16.7 M |
| map | 128×128 | 256×256 | up to 1001×1001 |
| tile index | one pointer per tile (`TilePointerIndex`: `first[y*W + x]`) | same | same |
| entities (peeps, cars, litter) | 5,000 × **256 B** slots = 1.25 MiB | 10,000 × 256 B | — |

**Operations** (`world/Map.cpp`):

* **Read a tile:** `p = first[tile]; do { …; } while (!(p++)->isLast());`. This is a linear scan
  of a handful of contiguous 8- or 16-byte records, i.e. one or two cache lines.
* **Insert** (`TileElementInsert`): copy the tile's whole run to the **end** of the used pool,
  inserting the new element at its sorted position. Point `first[tile]` at the copy, and mark the
  old slots free (OpenRCT2 sets `baseHeight = 255`). Appending is O(run length) and never moves
  other tiles.
* **Remove:** shift the rest of the run down by one and fix the `last` flag. The freed slot stays
  as a hole.
* **Reorganise** (`ReorganiseTileElements`): when the tail is full, copy every tile's run, in tile
  order, into a fresh array, which squeezes out all the holes. The originals did this into a fixed
  buffer, and the game shows the "zzz" cursor while it runs. OpenRCT2 doubles capacity only if
  compaction is not enough.
* **Invariant:** every tile always has at least the surface element, so a run is never empty.

### 3.3 The clearance check (`MapCanConstructWithClearAt`)

For a proposed `[base, clear)` and quadrant mask `Q` on a tile:

1. Off the map edge → fail.
2. For each non-surface, non-ghost element `e` on the tile: if `base < e.clear && clear > e.base
   && (e.quadrants & Q)` → **obstruction**. A callback may instead remove clearable scenery for a
   cost.
3. Surface water: if the water is above `base`: when `clear` also reaches above the water →
   *"partly above and partly below water"*; otherwise flag the placement **underwater**.
4. Surface terrain: if the surface lies entirely above the proposed box → **underground** (allowed
   for track and paths). If it partly cuts the box, compare each occupied quadrant's corner height
   with the base → fail if the ground pokes through.
5. Optional rules: a height limit above ground (except trees), ownership, and level crossings.

Cost: one tile's run, about a dozen compares per element. No other tile is touched, except that
multi-tile objects run the check once per tile of the footprint.

### 3.4 Multi-tile objects

Track pieces, large scenery and ride entrances are all written as **one element per tile**, each
carrying a **sequence index** into a static footprint table (offset, relative height, quadrants).
So clearance, painting and hit-testing stay per-tile. Removal starts from any piece: subtract that
piece's offset to find the origin, then delete every sequence.

---

## 4. The painter and draw pipeline

```
dirty blocks ─► dirty screen rects ─► per viewport ─► 32-px columns (zoom-scaled)
   └► PaintSessionGenerate: walk the tiles under the column (diagonal strip + 3 neighbours)
        └► per element: paint routine adds PaintStructs (sprite id + 3-D bbox + screen pos)
             parent structs ("AddImageAsParent"), children (same bbox), attached (overlay)
   └► bucket each struct by rotated (x + y) / 32 into a "quadrant" list
   └► PaintSessionArrange: per quadrant, topological sort by bbox overlap (CheckBoundingBox<rot>)
   └► PaintDrawStructs: blit sprites (RLE, palette indexed) through the column's clip rect,
        then attached sprites, then text (floating money, labels)
```

| piece | detail |
|---|---|
| **columns** | `ViewportRender` splits the dirty region into vertical strips one tile wide on screen. A strip touches few tiles, so the sort lists stay short and the paint storage (`PaintNodeStorage`: 1,024 fixed entries, then segmented overflow) usually needs no allocation |
| **generation order** | tiles are visited along the screen strip, back to front. Each tile also pulls in the neighbours whose tall sprites overlap into the strip |
| **PaintStruct** | bbox `{x, y, z, x_end, y_end, z_end}` (6 × i32), image id, screen position, map position, children/attached/next pointers, tile element pointer (for hit testing), interaction type: about 90 B |
| **quadrant bucketing** | key = rotated `x + y` of the bbox origin, divided by 32, giving `MaxPaintQuadrants = 2 × map size` buckets. Back-to-front across buckets comes for free; only items *inside* a bucket and its neighbour need sorting |
| **bbox sort** | `CheckBoundingBox<rotation>` decides whether A must be drawn before B (a separating-axis test in the rotated frame). OpenRCT2 has a legacy sort and a stable sort |
| **sprites (G1)** | `{data ptr, width, height, x_offset, y_offset, flags, zoomed_offset}`. 8-bit palette indices, mostly RLE-encoded per scanline (transparent runs are skipped) |
| **recolour** | palette **remap tables** swap the primary, secondary and tertiary colour ranges at blit time (one 256-byte lookup). **Ghost** = a translucent remap. **Water, fountains, lights** animate by **palette cycling**: rotating a few palette entries changes every on-screen pixel that uses them without redrawing anything |
| **zoom** | levels 0..3 (OpenRCT2 adds zoom-in); sprites carry a `zoomed_offset` to a pre-shrunk copy, so zoomed-out drawing blits fewer pixels |
| **dirty blocks** | `InvalidationGrid`: the screen is split into blocks (128×128 px in OpenRCT2's software engine; the original used smaller blocks), and one byte per block is set by `invalidate(rect)`. Every game change invalidates the screen rect of the changed element's sprite bounds. Each frame, only the dirty blocks are repainted, merged into rectangles |
| **scrolling** | `ViewportShiftPixels` moves the existing framebuffer pixels and invalidates only the strip that comes into view |
| **hit testing** | re-runs the paint session for a 1×1 rect at the mouse and picks the front-most struct whose sprite pixel is opaque and whose interaction type matches the tool's filter. Pixel-accurate picking, reusing the painter |

### 4.1 Why it fit in a 1999 budget

1. **Fixed arrays everywhere:** the tile pool, the tile index, a 256-byte slot per entity and fixed
   paint storage, so nothing is allocated per frame.
2. **Tiny records with tile locality:** an 8-byte element, and a tile's run sits in one cache line.
3. **Integer-only maths** in units of 8 and 32, with shifts instead of multiplies.
4. **Draw only what changed:** dirty blocks plus pixel-copy scrolling. A still screen costs ≈ 0.
5. **8-bit palette:** a quarter of the bandwidth of 32-bit colour. Recolour, ghosting and animation
   are palette tricks rather than pixel redraws.
6. **Pre-shrunk zoom sprites** and RLE skipping of transparent pixels.
7. **Column-wise painting:** short sort lists, bounded paint storage, cache-friendly framebuffer
   writes.
8. **Self-contained per-tile data,** so every query is local: no global spatial structures to keep
   in sync.

---

## 5. Mapping to 3MAGIC

### 5.1 Concepts

| 3MAGIC thing (D105, D107) | RCT counterpart | element kind in the prototype | notes |
|---|---|---|---|
| table top / terraces / island | surface + land heights | `surface` (slope, water, style) | terraces are land steps; corner slopes give ramps |
| still water / canal basin | surface water level | `surface.p[1]` | raise and lower water with RCT's rules; animated by palette cycling |
| **waterway** (outlines the grid; the user guides the flow) | footpath (+ queue for single-line runs) | `channel`: flat or sloped, auto-join edges, `queue` flag = max 2 links | essences flow along linked edges; a slope is a cascade (one step down) |
| **dams / gates** | wall/fence on a tile **edge** | `dam`: edge in `dir`, no quadrants | blocks flow across that edge; never blocks module placement |
| "drag from input to output channel" | path drag + auto-join | `placeLink` along a drag path (L-shaped or A*) as one action | Query on hover = ghost route + cost |
| **modules** (free placement, cables) | small scenery: quarter, half or full tile | `module`: quadrant mask, height, rotation, type id | "free" = quarter-tile snap plus an optional visual sub-offset; clearance stays on quadrants |
| **cables** | footpath-like connectors (or edge walls) | `cable`: path-like, auto-joining, 1 step tall | ports live on modules. Optionally, cables are splines *over* the grid (not elements) with only their anchors as elements; see §6.3 |
| **vials, rooms, the cauldron** (multi-tile) | large scenery / track piece with sequence index | `large`: per-tile piece, group id, `seq` | all-or-nothing placement, rotate in 4 steps, delete from any piece |
| module upgrades on top | path additions / stacked scenery | `module` at a higher `base` | stacking via the height interval |
| central grid cell types (D105 3×3) | ride-type restrictions | a *zone* bit on the surface (like ownership) | lets the cauldron and brew map stay pinned |
| hover preview, cost | ghost + Query | `.query` / `.ghost` modes | "cost" = CPU/latency budget of the module's DSP, shown like a price |
| bulldozer | clear-scenery tool | `clearRect` | with undo (CRDT) |

### 5.2 Controls for 3MAGIC (keep RCT's grammar, rebound to 3DAW conventions)

| gesture | RCT origin | 3MAGIC |
|---|---|---|
| hover with a tool armed | ghost + cost | ghost module or route plus its DSP cost and validity tint; error tooltip on dwell (D96) |
| click | Execute | place / connect |
| **R** (we keep **Z** as an alias) | rotate object | rotate the ghost 90°. **Z** clashes with 3DAW's zoom/undo habits, so **R** is primary |
| **Shift** + drag vertical | placement height | raise or lower the module level (stacked shelves) |
| **Ctrl/⌘** hover | lock height to hovered element | snap to the hovered module's height or port |
| LMB drag up/down with the land/water tool | land/water step | raise or lower terraces or the water level |
| drag from port to port | path drag | lay a cable or channel route |
| **[ / ]** | rotate view | 4 views. In 3MAGIC rotation is optional, because pre-rendered plates (D101) need 4× the art; start with 1 view plus a "flip" (2 views) |
| wheel / pinch | zoom | integer pixel scales only (pixel art, D107): 1×, 2×, 3×, 4× |
| **Space** + drag, MMB | scroll | pan |
| **X**-ray toggle | underground / see-through | show channels under modules; clip everything above a height |
| **Esc** | cancel tool | cancel |
| **Delete** / bulldozer tool | demolish | remove (undoable) |

---

## 6. Proposed Zig data layout

### 6.1 Map (what the prototype implements)

```zig
pub const Element = extern struct {   // 16 B, 4 per cache line
    kind: Kind,   // surface, channel, dam, cable, module, large
    flags: u8,    // 0-3 quadrants, 4 ghost, 5 hidden, 7 last-on-tile
    base: u8,     // height units; 1 unit = 8 art px; land/water step = 2 units
    clear: u8,
    dir: u8,      // 0-1 rotation/edge/slope dir, 2 sloped, 3 queue (max 2 links)
    edges: u8,    // channel/cable: connected edges (+ corners)
    id: u16,      // object type (module type from the ZON registry)
    group: u16,   // module instance id / large-object group id
    seq: u8,      // large: piece index
    p: [5]u8,     // surface: slope, water, style; module: sub-offset x,y; …
};
pub const Map = struct {
    elems: []Element,  // fixed pool, allocated once
    twin:  []Element,  // compaction target (pointer swap), allocated once
    first: []u32,      // per tile: index of its run
    dirty: []u64,      // 1 bit per 8×8-tile chunk
    queue: []u32, seen: []u64,  // flood-fill scratch, allocated once
};
```

* **Why 16 B and not 8:** a u16 type id plus a u16 instance id do not fit in RCT's 4-byte payload,
  and at 3MAGIC's size (a few thousand elements) the extra 8 bytes cost nothing. The `extern`
  layout means the map can be memcpy'd straight into the save file or a CRDT snapshot.
* **Heights:** u8 units. 1 unit = 8 *art* pixels. A land or water step is 2 units (16 art px,
  matching RCT's look). The concepts' "24 pt per elevation step" (SANCTUARY.md) becomes an art
  decision at the chosen pixel scale.
* **AoS for the map, SoA for module state.** Tile runs are read together (base, clear, flags, kind:
  the first 4 bytes of every element on one tile), so AoS 16 B records win: one tile, one cache line.
  Data iterated **across all modules** (DSP parameters, animation phase, glow level, essence
  positions) goes in **SoA side tables indexed by `group` (instance id)**, and those tables are what
  the audio and animation code touches each frame. The map is touched only on edits, picks and
  repaints.
* **Pool sizing for 3MAGIC:** a grid of up to 64×64 tiles × 4 elements = 16,384 elements = 256 KiB
  (×2 with the twin pool). Fixed at workspace open, and `PoolFull` is a user-facing error that does
  not trigger a reallocation. Free-slot reuse and compaction are as in RCT.
* **Insert needs `run_len + 1` free slots at the tail** (it copies the run). Compaction runs
  automatically when the tail is full, and takes 0.09 ms at 128×128.
* **Determinism and collaboration (R6 CRDT model):** every edit is an action with `query`, `execute`
  and `ghost` modes on plain integers. That makes it trivially serialisable to the CRDT op log, and
  undo is the inverse op. (RCT had no undo; we must.)

### 6.2 Rendering in our WebGPU UI: GPU instanced sprites

| option | how | verdict |
|---|---|---|
| **A. CPU painter** (RCT-faithful) | software-blit palette sprites into a CPU framebuffer with dirty blocks, upload the dirty rects as texture sub-updates | Authentic and simple, but it duplicates the GPU pipeline 3DAW already has (R4), burns CPU on the UI thread at Retina sizes, and makes shader effects (D101 glow, emissive masks, liquids) awkward |
| **B. GPU instanced sprites** (recommended) | one compact sprite instance per element piece, drawn from a palette-indexed atlas in **submission order** (back to front), into a low-res pixel-art target, nearest-neighbour upscale | keeps RCT's order and the dirty-rect idea; the GPU does the blits; shaders add the D101 material masks |

**Pipeline (option B):**

1. **Order without sorting.** `Map.emit(rot, clip_z, out)` walks the rotated map **one diagonal
   at a time** (constant `rx + ry`), and within a tile the run is already base-sorted. The result
   is RCT's quadrant order directly, with no per-frame sort. Large objects are split into per-tile
   pieces with their own sprite slices (as RCT does with large scenery and track), so a diagonal
   walk is always correct for grid content.
2. **Free items** that are not tile elements (essence orbs in flight, cable splines, particles)
   get an iso depth key `(rx + ry) * 256 + z` and are **merged into the diagonal stream** at their
   diagonal. There are few of them (tens), so a small insertion sort per frame is enough. Only if
   art ever needs arbitrary overlapping boxes do we port RCT's `CheckBoundingBox` sort (§1).
3. **Instance format:** 8 B in the prototype (`sx, sy: i16; sprite: u16; z, quads: u8`). The GPU
   format can be 16 B with a palette row and flags. This is a separate `Kind.sprite` pipeline and
   does not use the 64-byte UI `Instance`: a 64×64 grid is ≈ 8k instances = 128 KiB per rebuild.
4. **Atlas:** an `R8Uint` palette-index atlas with a `256 × N` palette texture (rows = recolour
   remaps: category colours, ghost, invalid-red, day/night from D101's two moods). **Water and
   essence shimmer by palette cycling**, so animating the water is one 1 KiB palette upload per
   frame. D101's 4-channel material masks become a second atlas sampled with the same UVs.
5. **Static cache = the dirty-rect equivalent.** The static scene (surface, channels, modules,
   rooms) renders into a persistent **pixel-art render target** at art resolution. Edits mark 8×8
   chunks dirty (`Map.dirty`). Each frame:
   * if no chunk is dirty, reuse the target: **0 draws**;
   * otherwise compute the dirty chunks' screen rectangles (the union of the old and new sprite
     bounds), set a scissor, clear, and redraw only the instances of chunks whose screen AABB
     overlaps the rectangle, in diagonal order. This is RCT's invalidate-and-repaint, with a
     scissor instead of a block grid;
   * pan: the target covers the whole grid (small), so panning is a UV offset and nothing is
     redrawn. Zoom: integer upscale of the same target.
6. **Per-frame overlay:** essences, flowing water highlights, glow and blips (D102 reactive
   states), and ghosts are drawn every frame on top, from a small dynamic instance buffer. Glow uses
   the existing additive `Kind.orb`/shape kinds.
7. **Pixel look (D107):** render at art resolution (1 art px = 2 or 3 physical px, integer only)
   and upscale with a nearest filter. No sub-pixel sprite positions, so tile art stays crisp and
   matches RCT's exact-integer projection (`project()` in the prototype).
8. **Picking:** walk the emitted instance list **front to back** and test each sprite's alpha
   bitmask (1 bit per art pixel, built at atlas load). That is pixel-accurate like RCT, with no GPU
   readback latency, and well under 0.05 ms for a few thousand sprites. The hit gives
   `(tile, element index)` for the tool.
9. **Workspace gating (D101):** the atlas and targets are allocated only while 3MAGIC is active,
   so other workspaces pay nothing.

### 6.3 Cables: elements or splines?

D107 says modules are placed freely and connected by cables. Two options:

* **path-like cable elements** (prototype): routable, clearance-checked, auto-joining, cheap,
  very RCT;
* **splines between ports**: free curves drawn as overlay instances, with no map occupancy.

Recommendation: **ports and junction boxes are elements; the cable body is a spline** whose
control points snap to the quarter-tile grid. Routing (avoiding modules) can reuse the map's
clearance query along the spline's tile path. This keeps the free look while keeping RCT-style
validity checks.

### 6.4 Undo, collaboration, persistence

Each action is `(kind, x, y, z, params)`, with integer parameters and a deterministic result.
Executing it appends `{op, inverse}` to the CRDT log (R6 model). Ghost-mode actions never reach the
log. Saving the map is the run-ordered pool after `compact()`: element bytes plus a 16-byte header,
which can be zstd'd.

---

## 7. Performance budget

Measured on an Apple M3 Pro with `zig build bench` (ReleaseFast, one thread). The prototype is not
optimised beyond the data layout.

| operation | 64×64 | 128×128 | 256×256 | 3MAGIC budget | headroom |
|---|---|---|---|---|---|
| clearance query (one tile) | 14.7 ns | 10.9 ns | 16.2 ns | < 1 µs | ~100× |
| place module (query + execute) | 58 ns | 24 ns | 28 ns | < 50 µs per click | ~2000× |
| corner-raise preview (query) | 58 ns | 24 ns | 27 ns | per mouse move < 0.1 ms | ~4000× |
| land raise/lower 5×5 (execute) | 1.1 µs | 0.40 µs | 0.39 µs | per drag step < 0.1 ms | ~250× |
| ghost cycle: 3×2 object + sweep 7×7 | 0.43 µs | 0.44 µs | 0.61 µs | per mouse move < 0.1 ms | ~200× |
| lay channel + auto-join | 61 ns | 43 ns | 50 ns | per tile of a drag < 10 µs | ~200× |
| flood the whole waterway | 0.06 ms | 0.19 ms | 0.81 ms | on edit only, < 1 ms | ok up to 256² |
| emit all instances back to front | 0.02 ms (7.7k) | 0.11 ms (31k) | 0.68 ms (138k) | only on rebuild of dirty chunks | |
| compact pool | 0.02 ms | 0.09 ms | 0.45 ms | rare, < 1 ms | |
| memory, map + twin + scratch | 0.53 MiB | 2.13 MiB | 8.5 MiB | < 4 MiB | |

**Frame budget for 3MAGIC** (target 120 fps, 8.3 ms; the UI's share per D101 is ≤ 1 ms of GPU):

| stage | idle | while building | notes |
|---|---|---|---|
| map edits + ghost | 0 | < 0.01 ms | numbers above |
| instance rebuild (dirty chunks) | 0 | < 0.02 ms | one 8×8 chunk ≈ 64–256 instances |
| static target redraw | **0** | ≤ 0.1 ms GPU | scissored, a few hundred sprites |
| overlay (essences, shimmer, ghosts, glow) | ≈ 0.05–0.15 ms GPU | same | tens to hundreds of instances + palette upload |
| composite + nearest upscale | ≈ 0.05 ms GPU | same | one full-screen quad |
| picking | 0 | < 0.05 ms CPU per mouse move | alpha-mask walk |
| **total** | **≈ 0.1–0.2 ms GPU, ~0 CPU** | **≤ 0.4 ms GPU, < 0.1 ms CPU** | well inside D101's "don't make performance worse" |

Memory: map ≤ 0.5 MiB; atlas (R8 indices + R8×4 masks) for a few hundred sprites × 4 views at art
resolution ≈ 4–12 MiB; one static target at art resolution (e.g. 1440×900 R8 + mask) ≈ 3 MiB. That
is below the D101 plate budget, because indexed sprites are a quarter the size of RGBA plates.

---

## 8. The prototype

`experiments/R23-rct-building/` (Zig 0.16, std only):

```bash
cd experiments/R23-rct-building && zig build test
```

```bash
cd experiments/R23-rct-building && zig build bench
```

| feature | function | test |
|---|---|---|
| fixed pool, per-tile runs, `last` flag, tile index | `Map.init`, `run`, `insert`, `removeAt` | invariant checker `check()` in every test |
| compaction into the twin pool, no allocation after init, `PoolFull` | `compact` | "pool compaction reclaims holes" |
| clearance: height interval × quadrants, terrain (underground ok, cutting not), water partial | `clearance` | "place, clearance…", "terrain…", "water…" |
| query / execute / ghost modes, ghost sweep | `Mode`, `clearGhosts` | "ghosts never block…" |
| modules (quarter/half/full, stacking) | `placeModule` | "place, clearance…" |
| multi-tile objects: atomic, rotated, delete from any piece | `placeLarge`, `removeLarge` | "large objects…" |
| land: area raise levels from the lowest, corner raise → slope → steep, blocked by built things | `raiseLand`, `raiseCorner`, `cornerHeights`, `encodeCorners` | "slope encoding…", "land raise…", "corner raise…" |
| water raise/lower | `raiseWater` | "water…" |
| channels/cables: auto-join, slopes join along the slope, queue = max 2 links, removal unlinks | `placeLink`, `removeLink` | "channels auto-join…" |
| dams on edges, flow flood fill stops at dams | `placeDam`, `flowReach` | "dams stop the flow…" |
| bulldozer | `clearRect` | several |
| painter order for 4 rotations + height clip (see-through) | `emit`, `project` | "emit walks back to front…" |
| dirty chunks (8×8) | `markDirty`, `dirtyCount` | bench prints "one placement dirties 1 chunk" |

**Not covered (next steps):** a mountain/smoothing tool; footpath-style corner fill for wide
channels; route drag (A* over `clearance`); GPU sprite pipeline (`Kind.sprite`, palette atlas,
static target + scissor); alpha-mask picking; a CRDT op encoding for actions.

---

## 9. Recommendations and open questions for Jorik

1. **Adopt the data model as is** (§6.1). It is RCT's model with 16-byte elements, and it already
   covers modules, waterway, dams, cables and rooms.
2. **Adopt option B rendering** (§6.2): GPU instanced palette sprites in diagonal order, a cached
   static pixel target with scissored dirty-rect redraws, and palette cycling for water.
3. **Ask Jorik:**
   * **View rotation:** 4 views (RCT), 2 (flip), or 1 fixed view? Each view multiplies the art
     (Blender plates per D101), so the recommendation is 1 plus flip first.
   * **Height steps:** should modules stack in several levels (RCT-style building up), or is height
     only terrain and terraces?
   * **Cables:** spline over the grid (recommended) or routed path-like elements (closest to RCT)?
   * **Keys:** **R** rotate, **Shift** height, **Ctrl/⌘** height-lock, **[ ]** view rotate. OK to
     diverge from RCT's Z/Enter defaults?
