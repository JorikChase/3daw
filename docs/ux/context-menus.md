# Context menus (D81) and the Shift+Space palette (D80)

Status: built on `claude/context-menus`, both menu styles behind a setting, **list is the
default**. Jorik picks (D81). Code: `src/ui/ctx_menu.zig` (model, list + radial rendering,
input, MCP tree), hooks in `view.zig`; tests in `src/ui/ctx_menu_test.zig`.

## D80: Shift+Space opens the command palette

| App | Shift+Space | Source |
|---|---|---|
| 3DAW before D80 | nothing of its own: Space ignored Shift, so it was a second play/stop | `view.zig` keyDown |
| Ableton Live 12 | **Continue play from stop point** (Space returns to the insert marker) | [Live 12 shortcuts](https://www.ableton.com/en/live-manual/12/live-keyboard-shortcuts/), [Sweetwater](https://www.sweetwater.com/insync/19-ableton-shortcuts-know/) |
| Pro Tools | **Half-speed playback** (Cmd/Ctrl+Shift+Space = half-speed record) | [Evercast cheat sheet](https://evercast.us/blog/pro-tools-shortcuts), [Pro Tools Expert](https://www.pro-tools-expert.com/home-page/why-you-should-use-half-speed-playback-in-pro-tools) |
| FL Studio | not in Image-Line's manual; one third-party guide lists "play/stop from selection start" | [Image-Line shortcuts](https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/basics_shortcuts.htm), [RouteNote](https://create.routenote.com/blog/?p=17687) |

What changed:
- **Shift+Space toggles the palette everywhere**; ⌘K stays as an alias. The space the key also
  types is dropped, so the query starts empty. Inside the palette Shift+Space types a space
  (queries such as "Kick Drum" typed with Shift still held), Esc closes.
- **Live's continue-play** collides. 3DAW's Stop never rewinds (the playhead stays), so plain
  Space already continues from the stop point; the Arrange + Session preset still binds the
  action as `transport.continue` on **⌥Space** so Live hands find it.
- **Rebindable per workspace preset**: `toggles` with `action = "palette.open"` add keys for the
  palette; a preset that binds Shift+Space to another action (e.g. a future half-speed play in
  the Pro Tools-style preset) wins over the default, and ⌘K always works.
- Half-speed playback (Pro Tools) does not exist in 3DAW yet; when it does, the Edit + Mix
  preset can bind it to Shift+Space and keep ⌘K for the palette.

## D81: right-click on an empty part of a panel

Right-click (press) on empty space in the arrangement lanes, the track-header column, the
control bar, the device rack, the piano roll, the mixer, the browser and every other area opens
that panel's menu. Items keep their own right-click: clips, tracks, devices and notes select as
before, an EQ band keeps its band menu, area corners keep the area menu.

Kept short on purpose: **at most three actions + one "Customize" entry** per panel.

| Panel | Actions |
|---|---|
| Arrangement | Add audio track · Add MIDI track · Fit song |
| Track headers, mixer | Add audio track · Add MIDI track · Add return |
| Device rack | Add EQ · Add shaper · Find a device (⌘K on Devices) |
| Piano roll | Draw tool · Select tool · Fit clip |
| Browser | Collapse all · Expand all |
| Control bar | Command palette |
| Overview | Fit song |
| Info, status bar, Session, groove pool, tool editor | (Customize only) |

**Customize ▸** is the same five entries everywhere; what they hold depends on the panel:
- **Look ▸** Classic · Console · Terminal · Field · Minimal (the whole UI, D77), then the menu
  style setting: List menus · Radial menus.
- **Density ▸** Compact · Normal · Roomy — track height in the arrangement/headers
  (0.75 / 1 / 1.5 × the default), the area's own zoom elsewhere (0.85 / 1 / 1.25, D27).
- **Show ▸** the workspace parts round the panel that exist in this workspace (Overview,
  Browser column, Info, Status bar, Groove pool, Detail view) and the panel's own parts (piano
  roll: Ghost notes, Other tracks), checked when shown.
- **Layout ▸** Split right · Split below · Maximise · Float · Own window (· Swap view where the
  area has alternative editors) — the D27/D68 area operations.
- **Save to workspace** — the current layout, sizes and keys as a user workspace preset.

MCP: `ui_right_click {id | x,y}` opens it; its items are `ctx_menu.item.<k>` in `ui_get_tree` (nested items prefix their ancestors: `ctx_menu.item.3.5`)
(role `menu` for a sub-level, `menuitem` for an action, states `level`, `hot`, `checked`), driven
with `ui_click`; `ui_menu_style {style: list|radial}` sets the style (saved in
`workspaces.zon`). Keyboard while open: ↑/↓/Tab select, Return/→ open or run, Esc/← back.

## Two renderings of the same menu

**List** (default): a dropdown at the pointer; a sub-level cascades to the side on hover (instant,
D36) or click; press-drag-release with the right button runs the item under the release.

**Radial** (setting): the top level sits on a ring round the pointer, the first item at the top,
clockwise; each item owns the whole wedge out to the window edge, and the centre (a 22 pt dead
zone) goes back one level or closes. Sub-levels **fan out** from their parent on rings further
out (1.8×, 2.6×), spread wider than the parent's wedge and joined to it by branch curves; colour
sub-levels are swatch dots. Holding the right button and dragging through items opens each fan
on the way and releasing on a leaf runs it (mark-in-flow), so every path is a fixed stroke that
can be flicked before the menu draws. Details and before/after shots: `docs/ux/radial/`.

### Screenshots (1440 × 900 at 2×, taken over MCP)

| | Classic | Console |
|---|---|---|
| List, top level (arrangement) | ![](context-menus/classic-list.png) | ![](context-menus/console-list.png) |
| List, Customize ▸ Look | ![](context-menus/classic-list-customize-look.png) | ![](context-menus/console-list-customize-look.png) |
| Radial, top level | ![](context-menus/classic-radial.png) | ![](context-menus/console-radial.png) |
| Radial, Customize (drilled in) | ![](context-menus/classic-radial-customize.png) | ![](context-menus/console-radial-customize.png) |
| Radial, Customize ▸ Density | ![](context-menus/classic-radial-density.png) | ![](context-menus/console-radial-density.png) |
| List, device rack | | ![](context-menus/console-list-rack.png) |

## What the research says about pie / marking menus

- **Fitts's law.** Pointing time grows with distance / target width. In a pie menu every item is
  the same small distance away and its target is a wedge that widens with distance (effectively
  unbounded towards the screen edge), so selection is fast and almost error-free. In a list,
  distance grows with the item's position and the target is one 20 pt row.
- **Callahan, Hopkins, Weiser & Shneiderman (CHI '88), "An empirical comparison of pie vs. linear
  menus".** Eight-item menus: pie selection was faster (about 15 %) with fewer errors than a
  linear list; the gap was largest when items have a natural spatial or opposite-pair order.
- **Kurtenbach & Buxton (INTERCHI '93), "The limits of expert performance using hierarchic marking
  menus"; (CHI '94) "User learning and performance with marking menus".** Marking menus show the
  pie to novices (press and wait) and let experts flick a mark without it; marks were several
  times faster than selecting from the shown menu. Accuracy stays high up to **8 items per level
  and 2 levels** (depth 3 with 8 items gets error-prone), and on-axis directions (N/E/S/W) are
  more accurate than diagonals.
- **Zhao & Balakrishnan (UIST '04), simple-mark hierarchical marking menus**: breaking a deep
  selection into a sequence of short straight marks keeps accuracy at depth — the reason the
  radial here drills in on the same centre instead of chaining rings outward.
- **Blender pie menus** (since 2.72): hotkey-opened, up to 8 items in fixed compass slots, select
  by direction, "press, drag, release" for the fast path, sub-pies replace the current one at
  the same centre. The fixed slots are what makes them learnable.
- **Maya marking menus**: right-click (or a hotkey) round the object under the cursor, 8 compass
  items plus an overflow list below; experts work blind. The hotbox shows the full menu bar.

**Constraints that follow for 3DAW:** keep ≤ 8 items per ring and ≤ 2–3 levels (our deepest is
Customize ▸ Look with 7 items: within it); place items in fixed slots so direction becomes
memory; prefer compass slots for the most used items.

## Trade-offs in this app

| | List | Radial |
|---|---|---|
| Speed for regulars | good; Customize is always the last row | best once directions are learnt; marking flick without looking |
| First-time readability | best: labels in a column, check marks aligned | labels scattered round a ring; long labels widen pills |
| Variable item counts | fine | slots move when a panel has 1 vs 3 actions, so Customize lands W, N or S — weakens memory |
| Density / screen space | compact, no centre needed | needs ~200 pt round the pointer (centre is pulled in near edges) |
| Platform habits | macOS, Live, Pro Tools, FL all use lists | Blender, Maya users know it |
| Pen / tablet / trackpad flicks | ok | very good |
| Look fit | both theme the same tokens (Classic flat, Console framed) | Console's sci-fi frames suit it slightly better |

## Recommendation

**Keep the list as the default now, ship radial as the opt-in setting** (it is already one
toggle: Customize ▸ Look ▸ Radial menus, or `ui_menu_style`). Reasons: it matches every DAW
Jorik and collaborators already use, it reads best with our variable item counts, and Customize's
sub-levels have up to 7 items with text that benefits from a column.

If Jorik prefers radial after trying both, two follow-ups make it properly learnable: (1) **fixed
slots** — Customize always West, the panel's primary action always North, sub-level items in
stable compass positions even when a panel has fewer actions; (2) a short **press-and-hold delay**
(~250 ms) before showing the ring, so a quick right-drag is a pure mark (Kurtenbach & Buxton) —
that needs a D36 exception-free "delay", not an animation.

## Gaps

- Item menus for clips, tracks and devices (cut/duplicate/colour…) are not part of D81; items
  keep today's behaviour (select; EQ bands keep their menu).
- Look applies to the whole UI; per-panel looks (D59) would plug into Customize ▸ Look.
- Ctrl-click (the macOS one-button right-click) is not mapped to right-click yet.
- Radial slots are not fixed yet (see the recommendation).
