# Radial menu: fan-out rings and mark-in-flow gestures

Branch `claude/radial-fanout-af6ce9`, cut from main 3b4517f. The code is in `src/ui/ctx_menu.zig`; tests are in `src/ui/ctx_menu_test.zig`.

The ask: sub-levels fan out further from the centre, like a family tree, so each ring has room for more items. Every path to a leaf becomes a stroke shape you can learn and flick.

## Layout

- **Ring 0** is the top level, on a ring round the pointer as before. The first item is at the top and the rest go clockwise. Each item owns its whole wedge, out to the window edge.
- **A sub-level** opens as a ring segment centred on its parent's angle. Ring *d* sits at `1 + 0.8·d` × ring 0's radius: 1.8× for the first sub-level and 2.6× for the next. A ring moves further out, in 8 pt steps, only when it would otherwise touch the ring inside it.
- **Branch spread.** Children spread over at least 1.5× their parent's wedge, with at most 0.5 rad between neighbours. Neighbours otherwise sit as close as their pills allow, laid out from the middle outwards.
- **Branches.** Thin curves join the parent to each child.
- **The stroke for the hot item** is drawn in the accent colour: centre → each open parent → the item.
- **Dimming.** Items on inner rings that are not on the open path dim but stay readable.
- **Colours are swatches.** The 16 track and clip colours are drawn as swatch dots on the second ring. They no longer use 16 labelled pills crowded round the centre. The hot swatch's name appears in the centre chip.
- **Window edges.** A ring that would leave the window turns as a whole fan, in 0.1 rad steps up to a full flip. It is never shrunk. The centre still clamps only for ring 0, so it does not move while fans open.
- **No animation** (D36).

## Gestures (mark-in-flow)

**Hold the right button and drag.**
- Each sub-level under the pointer fans out as you pass it.
- Releasing on a leaf runs it.
- Releasing on a sub-level or on the centre runs nothing, and the menu stays open.
- Going back to the dead centre while holding folds the menu back to ring 0, so you can start the stroke again.

**Fast flicks.** The stroke is walked in 6 pt steps between pointer samples, so a fast flick still crosses every ring it passed. Hit-testing is geometric and does not depend on drawn nodes. Because of that, a flick that is down, moved and released before the menu's first frame still selects the right leaf.

**Stable shapes.** Items keep their order and angles across opens; they are never re-sorted by recency. A centre-to-leaf path is therefore the same shape every time the menu opens away from the window edges. `strokeTo(v, item)` returns that path.

**Plain right-click.** Click, then hover. A sub-level fans out on hover, and a click runs or opens. The centre goes back one level.

**Unchanged:**
- keyboard: ↑/↓/Tab select, Return/→ open or run, Esc/← back;
- the list style.

Ideas taken from the 3die audio tools and re-implemented, with no code copied:
- the orb's press-drag-release selection by direction;
- the wheel's "press, drag, release commits" mode;
- the blue mark for the current value, which became the checked dot.

## MCP ids

Top-level items keep `ctx_menu.item.<k>`. A nested item puts its ancestors' indices in front: `ctx_menu.item.3.5` is item 5 under item 3, for example Track colour ▸ Orange. The last number is the item's index, as before. The `ctx_menu` node's value gains `rings`.

## Tests

- **Ring radii and arcs**: the 1.8× and 2.6× radii, fans centred on the parent, spread wider than the parent's wedge, in order, nothing overlapping, nested ids.
- **Window edges**: every corner and edge at 1440 × 900 and 800 × 500. Every ring stays inside the window, none shrinks, and at least one turns.
- **Gestures**:
  - a flick through Track colour ▸ Green, queued entirely before the first frame;
  - releasing on a sub-level commits nothing;
  - clip Colour ▸ Mint by flick;
  - a slow stroke through Customize ▸ Look ▸ Console.

## Screenshots (1440 × 900 at 2×, over MCP, `scripts/radial_shots.py`)

| | before | after |
|---|---|---|
| clip menu | ![](before-clip.png) | ![](after-clip.png) |
| clip ▸ Colour | ![](before-clip-colour.png) | ![](after-clip-colour.png) |
| track header menu | ![](before-header.png) | ![](after-header.png) |
| header ▸ Track colour | ![](before-header-colour.png) | ![](after-header-colour.png) |
| header ▸ Customize ▸ Look | ![](before-header-customize-look.png) | ![](after-header-customize-look.png) |

The "before" shots were taken with a ReleaseFast build of 3b4517f. The "after" shots were taken with this branch. To retake them:

```bash
HOME=$(mktemp -d) zig-out/bin/3daw --no-audio --no-plugin-scan   # prints the MCP port
python3 -I scripts/radial_shots.py --port <port> --prefix after
```
