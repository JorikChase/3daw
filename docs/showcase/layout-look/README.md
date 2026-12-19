# D191 Layout & Look: three options

All images are 3DAW's own offscreen renders (`scripts/usertest_layout_look.py`), over an
8-track arrangement in the default look. The sheet opens with ⌘⌥⇧W, ⇧Space "Layout & Look" or
Layouts ▸ "Layout & Look…"; it is not visible in the default Live view until you open it.

All three options use the same parts:
- **Layout cards:** a thumbnail of each workspace's panels. Click one to switch. "Save as mine"
  saves your own; your cards are marked "yours".
- **Look cards:** a small window drawn in each look's own colours. Click one to switch. Below them
  are the app-wide Glass (Clear / Solid) and right-click (List / Radial) settings, and the
  Specimen panel's four looks.
- **Panel map:** the current workspace as boxes. Click a panel to set its view, size
  (Compact / Normal / Roomy), place (Docked / Floating / Own window), glass (Auto / Clear / Solid)
  and its own look (the Specimen panel). Split or remove it, or drag one panel onto another to
  swap them.

## A: Tabs (built as the default)

Layouts, Looks and Panels each get their own tab, so there is one choice per screen, with big
cards. This is the simplest option for a beginner, and it fits a 1024 × 640 window.

- `a-tabs-layouts.jpg`
- `a-tabs-looks.jpg`
- `a-tabs-panels.jpg`

## B: One sheet

Everything is on one page: a row of layouts, two rows of looks, and the panel map. There are
fewer clicks, but the cards are smaller and the page is crowded on small windows.

- `b-sheet.jpg`

## C: Map first

The panel map is large, with a strip of layouts and a strip of looks above it. This suits people
who mostly rearrange panels. It is the least clear option for first-time users.

- `c-map.jpg`

## For Jorik to pick

1. Should A (Tabs) stay the default, or do you prefer B or C? Over MCP (`ui_layout_look`), all
   three can still be compared.
2. **Per-panel app look:** right now only the Specimen panel has a look of its own. Every other
   panel uses the app look. Should any panel be able to use any look (for example, the mixer in
   Console while the rest is Classic)? That needs a second set of theme colours per panel.
3. Should the top bar get a visible button for this sheet (next to the Layouts button)? For now
   it lives inside the Layouts menu so the Live view stays unchanged.
4. **Live preview:** should a look card preview on hover before you click? Today a click applies
   it, and clicking another card is the way back.
5. **Shortcut:** is ⌘⌥⇧W right (⌘⌥W stays the plain workspace menu)?
