# Radial menu: branches from the centre, one stroke per choice

The radial was first built as fan-out rings (rev 1, e3aa7cc). Jorik tried it: picking meant "three clicks around a wheel". He asked for something closer to the audio tools' seed-garden synth.

Rev 2 grows each sub-level as **branches out of the item the stroke has reached**. A choice is one continuous drag outward from the centre. The code is in `src/ui/ctx_menu.zig`; tests are in `src/ui/ctx_menu_test.zig`.

## How the synth does it (read, re-implemented in Zig, no code copied)

The synth's path menu works like this:
- the children of the node the finger has reached are laid out around that node, centred on the direction the finger came from;
- they spread at most 150°, and turn or lengthen only to dodge the screen edge and the path drawn so far;
- a child is taken by its angle from that node once the finger is 0.72 of the branch length out;
- coming back within 34 px of the node before steps back one level;
- the lift commits the path.

## Layout

- **Top level.** The ring round the pointer is as before: first item at the top, then clockwise. Each item owns its whole wedge out to the window edge.
- **A sub-level** grows out of its parent item. Its branches are centred on the direction from the parent's own fork to the parent, so each level continues the stroke outward.
- **Branch length** is `branch_r` = 76 pt. It grows (×1.2 … ×2.9) only when the items need room.
- **Spread** is at most 150° (`max_spread`), ideally 0.5 rad between neighbours, narrowed (×0.85, ×0.7) when that fits better. Neighbours sit as close as their pills or swatches allow.
- **Window edges.** Branches that would leave the window, or cover the open path or the hub, turn as a whole (0.1 rad steps, up to a flip) and lengthen. They are never shortened below `branch_r`.
- **Siblings.** Off-path items of earlier levels dim and stay visible. The layout avoids them where it can. One that a deeper level has to grow over (corners) is hidden, not hit, and not in the tree, as in the synth, which shows only the path.
- **Colours** are swatch dots. Track colour's 16 swatches are 16 branches out of the Track colour pill.
- **Drawing.** Branch curves leave each fork in the incoming direction. The stroke to the hot item is drawn in the accent colour.
- **No animation** (D36).

## Gestures

**Hold the right button and drag outward:**
- the branch nearest the stroke's direction, measured from the current fork, is hot;
- a sub-level is taken at 0.72 of its branch length, and its branches grow on from there;
- releasing on a leaf runs it;
- coming back within 34 pt of the previous fork steps back one level;
- releasing on a sub-level or the centre runs nothing, and the menu stays open.

**Two levels deep** is a single drag with no clicks in between. For example: centre → Customize → Look → Console.

**Fast flicks.** The stroke is walked in 6 pt steps between pointer samples, and the picking is geometric. A flick that is down, moved and released before the menu's first frame still picks the right leaf.

**Stable shapes.** Items keep their order and angles across opens; they are never re-sorted by recency. `strokeTo(v, item)` returns the centre-to-leaf path, which is the shape to learn.

**Without a held button:** hovering a pill opens its branches, a click runs or opens, and the centre goes back. The keyboard and the list style are unchanged.

## MCP ids

Top-level items keep `ctx_menu.item.<k>`. A nested item puts its ancestors' indices in front: `ctx_menu.item.3.5` is item 5 under item 3, for example Track colour ▸ Orange. The last number is the item's index, as before. The `ctx_menu` node's value gains `rings`.

## Tests

- **Branches**: they fork at the open item, centred on its direction mid-window; they stay within 150°, in order, with nothing overlapping or hidden. Every colour and every look is an outward stroke: each leg ends further from the centre and turns less than 90°. The nested ids are checked.
- **Window edges**: every corner and edge at 1440 × 900 and 800 × 500, for Track colour, Customize ▸ Look and Customize ▸ Show. Everything shown stays inside the window, nothing is shorter than `branch_r`, and at least one level turns.
- **Gestures**:
  - a flick through Track colour ▸ Green, queued entirely before the first frame;
  - releasing on a sub-level commits nothing;
  - clip Colour ▸ Mint by flick;
  - one slow drag through Customize ▸ Look ▸ Console, with no clicks, checked to be outward.

## Screenshots (1440 × 900 at 2×, over MCP, `scripts/radial_shots.py`)

| | before | after |
|---|---|---|
| clip menu | ![](before-clip.png) | ![](after-clip.png) |
| clip ▸ Colour | ![](before-clip-colour.png) | ![](after-clip-colour.png) |
| track header menu | ![](before-header.png) | ![](after-header.png) |
| header ▸ Track colour | ![](before-header-colour.png) | ![](after-header-colour.png) |
| header ▸ Customize ▸ Look (at the window edge: the levels turn) | ![](before-header-customize-look.png) | ![](after-header-customize-look.png) |
| empty lane mid-window ▸ Customize ▸ Look | ![](before-lane-customize-look.png) | ![](after-lane-customize-look.png) |

"Before" is a ReleaseFast build of 3b4517f, the rings before this branch. "After" is rev 2, the branches. To retake them:

```bash
HOME=$(mktemp -d) zig-out/bin/3daw --no-audio --no-plugin-scan   # prints the MCP port
python3 -I scripts/radial_shots.py --port <port> --prefix after
```
