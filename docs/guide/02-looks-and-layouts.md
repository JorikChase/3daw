# Looks and layouts

[← Guide](README.md)

3DAW separates **how it looks** (the *look*: colours, shapes, fonts) from **how it is laid out**
(the *workspace*: which panels sit where). You can change either at any time without touching
your song.

When 3DAW opens for the first time it looks and is laid out like Ableton Live: the **Arrange +
Session** workspace in the **Classic** look. Everything else is in one menu: the **grid button**
right of the gear at the top right.

![The workspace menu](shots/02-workspace-menu.png)

## Workspaces (layouts)

The grid button's menu lists every workspace. The one you are in has a dot; click another to
switch:

| Workspace | What it is like |
|---|---|
| **Arrange + Session** (the default) | Close to Ableton Live: browser on the left, Session or Arrangement in the middle, the clip or devices below, track headers on the right, Main at the bottom. |
| **3DAW Default** | Arrangement on top, devices below. |
| **Patterns + Playlist** | Close to FL Studio: channel rack, playlist, mixer. |
| **Edit + Mix** | Close to Pro Tools: an edit window and a mix window, edit modes on F1, F2 and F4. |
| **Alien Studio** | A colourful sound-design space with its own look. It is the only place with animation. |
| **3MAGIC** | The alchemy grid. |

Workspaces you saved yourself are listed too, marked *(yours)*.

**Workspace ▸** in the same menu:

- **Save as a new workspace** keeps your layout as your own.
- **Rename …** opens Shift+Space on `rename workspace `: type the new name and press Return.
  Renaming a built-in workspace makes a renamed copy that is yours; the original stays.
- **Delete** (only for your own) removes it from the list. The file is kept next to the others
  as `….zon.deleted`, so nothing is lost for good.
- **Reset to its preset** puts the layout you are in back the way it shipped.
- **Reset all to the default setup** goes back to Arrange + Session in Classic.

**⌘⌥←** / **⌘⌥→** switch to the previous / next workspace. Each workspace keeps its own key
shortcuts: press **⌘?** to see the ones for where your pointer is
([Shift+Space, right-click and ⌘?](03-shift-space-and-right-click.md)).

![Arrange + Session](shots/02-arrange-session.png)

## Looks

The default look, **Classic**, is close to what Ableton Live users know. **Console** is 3DAW's
own: framed modules, a colour per tool, LED-style readouts.

![The Console look](shots/02-console.png)

Three ways to switch:

- The grid button → **Look: Classic ▸** lists every look; the one you are in has a dot.
- Right-click an empty part of any panel → **Customize ▸ Look** → Classic, Console, Terminal,
  Field or Minimal.
- **Shift+Space** and type `look` (or `theme`, or part of a name): rows like **Look: Console**,
  **Look: Studio Dark** switch the whole window.

**Customize ▸ Density** (Compact, Normal, Roomy) makes everything smaller or bigger.

## From the keyboard

- **Tab** until the grid button has a ring, **Return** opens the menu, the arrow keys move,
  **Return** picks.
- **Shift+Space**, then `Workspace:` or `Look:` and a name. Letters in order are enough:
  `edmx` finds Edit + Mix, `pat play` Patterns + Playlist, `clsc` Classic.

## Areas: split, join, float

Every panel is an **area** (the idea comes from Blender). Any area can show any editor, and
you can cut the window up however you like.

- **Click an area's corner**, or its editor name, for its menu. There you can change what the area
  shows, split it, join it with a neighbour, maximise it, float it, or open it in its own window.
- **Drag a corner** (the three dots) into the area to split it, or onto a neighbour to join the
  two (the neighbour goes).
- **Shift-drag a corner**, or drag a header out, to float an area over the window. Drag a
  floating area's header off the window to give it its own window (handy on a second screen);
  **Dock** puts it back.
- **⌘ + scroll** zooms one area. **⇧⌘M** maximises the area under the pointer and restores it.
- Double-click a divider to make both sides equal.

![The area menu](shots/02-area-menu.png)

**Workspace ▸ Save as a new workspace** (grid button) keeps your layout as your own. If you get
lost, **Workspace ▸ Reset to its preset**, or the area menu's **Reset workspace to its preset**,
puts the layout back.
