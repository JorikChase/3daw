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

## The open questions, as chosen (D191, D196)

Built with the recommended answers; each can still be changed.

1. **Tabs stay the default.** One choice per screen; B and C remain over MCP (`ui_layout_look`).
2. **Any panel can wear any look** (D196), and separately any colours.
3. **No extra top-bar button.** The Live default keeps its top bar (D122): the sheet is in the
   layouts menu (grid button), ⇧Space and on ⌘⌥⇧W.
4. **Pointing at a card previews it** in the whole app (or the one panel); leaving brings back
   what was set, a click keeps it, ⌘Z in the sheet takes it back.
5. **⌘⌥⇧W stays**, next to ⌘⌥W for the plain menu.
