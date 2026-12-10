# 3MAGIC — the in-app grid (D107, D108), first version

Branch `claude/alchemy-concept`. Design boards: `design/concepts/alchemy/` (3magic-pixel,
3magic-layout); research: R23 (`docs/research/R23-rct-building.md`,
`experiments/R23-rct-building/`).

## What is built

- **Tile map** `src/ui/magic/tilemap.zig`: the R23 prototype ported (16-byte elements in one
  height-sorted pool, clearance + quadrant test, land raise/lower, auto-joining channels and
  cables, dams, flow reach, large objects, ghosts), with its tests, plus `removeDam`, `removeTop`
  (eraser) and `linkAt`. Map is 20 × 16 tiles.
- **Rendering** `Kind.iso` (`src/ui/ui.wgsl` `isoFrag`): one GPU instance per element, an
  isometric prism quantised to an art-pixel grid (3 physical px per art pixel), face shading by
  ordered dithering, tile grout, moss speckle, channel water arms by edge mask, cable runs,
  module light stripes, dam planks, ghost / invalid tints. Placeholder pixel art in the
  3magic-pixel style until Blender plates / hand-made sprites (D101). Elements are emitted back to
  front **one diagonal at a time** (no sort); balls are merged into the same diagonal walk.
- **Editor** `src/ui/magic_ui.zig` (area editor `magic`, label "3MAGIC"):
  tools Module · Waterway · Cable · Dam · Raise · Lower · Erase; a module-type cycle (cauldron,
  mortar, heat sink, filter, vial); **ghost preview** under the pointer (red when blocked);
  **drag to route** a waterway or cable (an L path, auto-joining); **click a channel edge** to
  toggle a dam; Raise/Lower one tile (Shift inverts); **flip** (fixed view + flip, D108);
  keys **R** rotate, **[ ]** flip, Ctrl/⌘ height-lock while routing, Esc cancels a route.
- **Essence balls** flow along linked channels (1.8 tiles/s), spawn at a channel end, stop at
  dams, leave at dead ends; ticked by the animation clock (frozen headless).
- **Workspace preset** `design/presets/3magic.zon` ("3MAGIC"): the grid on top, arrangement and
  devices below.
- **MCP** tool `magic` (op: state, tool, place, route, dam, land, erase, flip, rotate, step,
  preview) and tree ids `magic.map`, `magic.tool.<tool>`, `magic.tile.<x>.<y>.<kind>` (a second piece of the same kind on that tile, stacked above or below, is `….<kind>.2`).

Screenshots (over MCP, `--no-audio --no-plugin-scan`): `design/concepts/alchemy/renders/ingame/`
— `01-3magic-normal`, `02-3magic-flipped`, `03-placing-waterway-route` (ghost route),
`04-placing-module-ghost`, `05-placing-blocked`, `06-dam-opened-balls-flow`.

## Not yet

- The map lives in the view (per session); persistence in the project + CRDT (R23 §6.4) next.
- Atlas sprites (`Kind.sprite`, palette-indexed R8 atlas + D101 masks) and the cached static
  layer with dirty chunks; today every element is redrawn each frame (≈ 400 instances, cheap).
- Slopes are not drawn (whole-tile terraces only, D108); large multi-tile objects are not exposed.
- Modules are not yet bound to real devices / essences (D102); balls are visual only.
- Pixel-accurate picking uses the top diamond only (modules are picked through their tile).
