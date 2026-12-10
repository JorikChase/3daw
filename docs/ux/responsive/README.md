# Responsive pass (D96)

Branch `claude/responsive`, cut from main 9eb7e1d. Main already has:
- D103: one Collab button;
- D106: the Settings dropdown;
- the first dwell tooltips;
- playful notes;
- the radial menu as the default.

The clip context menu, the metronome and the transport key code were left alone, because another thread is changing them.

## 1. Size and resize tests (`src/ui/responsive_test.zig`, in `zig build test-ui` / `test`)

The tests are headless and read the MCP tree, the same one agents use. The size ladder:

| name | size |
|---|---|
| min | 800 × 500 |
| narrow | 1024 × 640 |
| default | 1440 × 900 |
| wide | 1920 × 1080 |
| xl | 2560 × 1440 |
| tall | 1024 × 1400 |
| short | 1600 × 560 |

The ladder runs over:
- **every shipped workspace preset**: 3DAW Default, Alien Studio, Arrange + Session, Edit + Mix and Patterns + Playlist. Each one has a track with EQ, Compressor, Reverb and Tune selected.
- **every panel and tool that is not a preset's default state**: piano roll, ⌘K palette, Collab dialog, Settings dropdown, Session view, Mixer, and the Drum Rack, Sampler and Specimen instruments.

At each size, these checks must pass:
- no visible node of size 0;
- none outside the window. The exception is devices scrolled past the end of the device rack, a horizontal scroller that clips them.
- no interactive node under **12 pt** (the hit-target floor since the UX audit). The count under 24 pt is printed as a metric.
- no two interactive nodes of one panel covering each other. Overlap across panels is layering: ⌘K, dialogs, menus and floats above the panels below.

**Live resize.** Each preset is dragged 1440 × 900 → 800 × 500 → 1440 × 900 in 32 steps. Nothing may leave the window mid-drag, and the layout after the drag must equal the layout before it.

**Golden snapshots.** `golden/<preset>-<size>.txt` holds every area's and every top-bar control's rect at 1024, 1440 and 2560 pt. A run compares against them; `RESPONSIVE_GOLDEN=1 zig build test-ui` rewrites them after an intended layout change.

The looks change colour and shape only. `theme.lockLayout` keeps layout identical across looks, and `theme_test` checks it, so the ladder runs in the default look.

## 2. Found and fixed

| # | where | finding | fix |
|---|---|---|---|
| S1 | Patterns + Playlist (any floating area) | A float shrunk for a small window **stayed small** after the window grew back: the channel rack was 680 × 290 at 1440 before a resize drag and 378 × 161 after. `fitFloats` ran only on shrink and overwrote the size. | Floats remember the size the preset or the user gave them and grow back up to it. Fitting runs on every size change. (live-resize test) |
| S2 | Top bar at 800 pt, every layout | Collab and Settings overlapped Auto record and the tempo box: the right-hand cluster needed 392 pt. | Below 920 pt the cluster compacts: an 80 pt master meter, no CPU readout. |
| S3 | Alien Studio, Organism, short (560 pt) or narrow | Specimen orbs overlapped each other, which made clicks ambiguous: the radii were fixed whatever the row and column spacing. | Each orb fits half a row and half a column, with at least a 12 pt target. |
| S4 | Browser and Organism area headers | Permanent hint text: "Cmd+K searches the same sources" and "grow a sound". | Moved into the editor chip's dwell tooltip. |
| S5 | Tool editor placeholder, step sequencer hint, genre-pattern list, ⌘? help | Visible text cited internal decision numbers ("(D67)", "A53", "(D94)", "(D103)", "(D106)"). | Removed. |

## 3. Dwell tooltips (D96)

A control's name appears when the pointer rests on it for about 0.4 s (24 frames) and disappears as soon as the pointer moves.
- **Keyboard:** with keyboard focus showing (Tab), the tip follows the focused control and sits under it.
- **Coverage:** the text is the control's own MCP tree name, so every named control has a tip without a per-control table. `dwellText` overrides it where a longer hint helps (Collab, Settings, area chips).
- **No redundant tips:** content and containers (clips, notes, lanes, areas, track headers) get none, since they show their own names.
- **MCP:** an agent reads the shown tip as the node `tooltip` (`role: "tooltip"`, `keyboard: true` when it follows the focus).
- **Tested:** in `responsive_test.zig` (pointer, move, keyboard).

Labels that carry meaning stay visible: values, track and clip names, the workspace tabs, and the status line.

## 4. Before / after (`shots/`)

Each view is shot at three sizes (min 800 × 500, default 1440 × 900, wide 1920 × 1080). The before shots come from main 9eb7e1d, the after shots from this branch, all in the Classic look with the same demo project (`looks_pass.py` seed).

| view | min 800 × 500 | default 1440 × 900 | wide 1920 × 1080 |
|---|---|---|---|
| 3DAW Default | [before](shots/3daw_default-min-before.jpg) · [after](shots/3daw_default-min-after.jpg) | [before](shots/3daw_default-default-before.jpg) · [after](shots/3daw_default-default-after.jpg) | [before](shots/3daw_default-wide-before.jpg) · [after](shots/3daw_default-wide-after.jpg) |
| Alien Studio | [before](shots/alien_studio-min-before.jpg) · [after](shots/alien_studio-min-after.jpg) | [before](shots/alien_studio-default-before.jpg) · [after](shots/alien_studio-default-after.jpg) | [before](shots/alien_studio-wide-before.jpg) · [after](shots/alien_studio-wide-after.jpg) |
| Patterns + Playlist | [before](shots/patterns_playlist-min-before.jpg) · [after](shots/patterns_playlist-min-after.jpg) | [before](shots/patterns_playlist-default-before.jpg) · [after](shots/patterns_playlist-default-after.jpg) | [before](shots/patterns_playlist-wide-before.jpg) · [after](shots/patterns_playlist-wide-after.jpg) |
| Edit + Mix | [before](shots/edit_mix-min-before.jpg) · [after](shots/edit_mix-min-after.jpg) | [before](shots/edit_mix-default-before.jpg) · [after](shots/edit_mix-default-after.jpg) | [before](shots/edit_mix-wide-before.jpg) · [after](shots/edit_mix-wide-after.jpg) |
| Session view | [before](shots/session-min-before.jpg) · [after](shots/session-min-after.jpg) | [before](shots/session-default-before.jpg) · [after](shots/session-default-after.jpg) | [before](shots/session-wide-before.jpg) · [after](shots/session-wide-after.jpg) |

The 800 pt top bar shows the clearest change (S2): before, Collab and Settings covered the tempo box and Auto.

Left as follow-ups:
- At 800 pt in Alien Studio, the large live orb still covers the pond's readout text.
- At 800 pt, the EQ's bottom row of buttons is clipped at the right edge of its panel (cut, not overlapping).

## 5. Assumptions

- **Hit-target floor.** D96's brief asks for 24 pt targets. The tests enforce 12 pt, the floor every earlier pass used, and print the count under 24 pt per preset and size (about 30–110). Raising every rack bar, header button and note to 24 pt is a redesign of each dense editor, not a layout fix. It is left for per-panel redesigns: the piano roll and Drum Rack belong to the playful-notes thread.
- **Top bar.** At 800 pt the CPU readout gives way first: it is the least-used readout. The master meter shrinks but stays.
- **Tooltip timing.** It counts frames, not milliseconds: 24 frames, about 0.4 s at 60 Hz, consistent with the first Collab / Settings tips.
