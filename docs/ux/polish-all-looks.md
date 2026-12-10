# Polish pass over every look × layout

Branch `claude/polish-all-looks` from origin/main 8e22816 (2026-12-08). 12 commits, nothing pushed.
Scope: every look on main — **Classic** (default, D77), **Console**, **Terminal**, **Field**, **Minimal**,
**Alien Studio** (+ **Abyss**, **Daylight**), plus the built-in **Studio Dark / Light** — in every
layout: **3DAW Default**, **Arrange + Session**, **Alien Studio**. The 3die look and context menus
belong to other threads and were not touched.

## 1. Method

| check | how | tool |
|---|---|---|
| every look × layout | `workspace_switch` × `ui_theme_set` over MCP, screenshot + contact sheet per layout | `scripts/looks_pass.py` (new) |
| window sizes | 1024×640, 1440×900, and the largest macOS allows here (1800×1130) | `3daw --size WxH` (new) |
| clipping / overflow / overlap / tiny targets | tree checks per combination: nodes outside the window, interactive nodes overlapping, under 12 pt, size 0 | `looks_pass.py` |
| stale state on switching | the tree of the first combination, captured again after visiting all others | `looks_pass.py` |
| contrast | the theme guard (`ui_theme_get` warnings) plus pixels measured in the screenshots where surfaces are translucent | `looks_pass.py`, guard rails |
| hover / press / focus / cursor / dead controls / undo | the UX-audit pass, once per look (3DAW Default layout) | `scripts/ux_pass.py` |
| frame cost | `zig build bench-ui -- --theme <look>`: 200 tracks, 8 525 clips, 120 Hz | bench-ui |
| web | `zig build web`, `scripts/web-serve.py`, the built-in browser (Chrome engine), the page's `tdaw.tree()` hook | browser pane |

Test runs use `--prefs DIR` (new) so they never write the user's
`~/Library/Application Support/3DAW/workspaces.zon` (see §6).

## 2. Findings ranked by impact, and what happened to each

| # | impact | finding | where | status |
|---|---|---|---|---|
| P1 | **High** | **Alien Studio text unreadable on its glass** in all three moods: track names on the header plate 1.5:1 (Lagoon, Daylight) / 2.9:1 (Abyss), top bar 2.4:1, ruler numerals 2.0:1. White text on white-frosted glass under the glass sheen. | shots `before-alien-studio.png`, `before-daylight.png` | **fixed** 09a69d6: navy glass at strength 0.4, navy text surfaces, near-white secondary text. Now names 5.0–5.2:1, top bar 4.4:1, ruler 3.8:1, lanes and device bodies 7–8:1, and the look stays glossy Aero |
| P2 | **High** | **Small windows lose the arrangement**: a device-area height saved in a tall window (workspaces.zon) was restored as is; at 1024×640 the arrangement got 29 pt, no track visible | `before-1024-classic.png` | **fixed** 771d14b: restored, switched-to and shrunk-window heights are fitted (≥ 120 pt of lanes or 22 % of the window); a live drag can still go to the ruler (M5) |
| P3 | **High** | **Workspace tabs cover the transport** below ~1300 pt: at 1024 "3DAW Default" sat on the tempo field and the view label | `before-1024-classic.png` | **fixed** f489429: tabs shrink with ellipses → only the active tab (click = next) → the look toggle gives way (still in ⌘K/MCP, D77) |
| P4 | **High** (web) | **The web build had one workspace and two looks**: presets and themes were shipped but never listed (no directory listing in a browser) or loaded; web ⌘K offered only Classic/Console | browser | **fixed** c8e101b: `.index` files, workspace startup, "Look: …" rows; 21a6644: workspaces persist across reloads |
| P5 | **Medium** | **⌘K Return ran a stale result**: keys and Return in one frame ran the top hit of an older, shorter query ("field" + Return added a Limiter) | web, also desktop with fast typing/paste | **fixed** 8e3e50a |
| P6 | **Medium** | **Theme guard reported false failures and missed real ones**: it measured raw translucent colours (Alien Studio device body "1.0:1") and never the surfaces text actually sits on | `ui_theme_get` | **fixed** 03818fc: composites over bg.app and the Aero glass tint, also checks surface.raised; a test holds the Alien moods ≥ 4.5:1 |
| P7 | **Medium** | **Studio Light: every tool colour fails on its light display wells** (1.0–2.8:1; shaper lime 1.0:1) | guard | **fixed** a1823f7: dark display wells |
| P8 | **Medium** | **Long track names run under the A chip in every skinned look** (Console, Field, Terminal, Minimal: "Vox with a rather lon[A]ack"); Session strip names cut mid-glyph | `before-field.png` | **fixed** caf1de4 |
| P9 | **Medium** | Header gain readout white on a light fill (Alien Studio "0.0 dB" vanished) | `after` check of P1 | **fixed** in 09a69d6 (`View.inkOn`) |
| P10 | Low | `classic-tuning.json` (a proposal, not a theme) listed as a pickable look | `ui_theme_list` | **fixed** 03818fc: files without a `$theme` header are skipped |
| P11 | Low | Browser item descriptions and the empty Sample orbs hint cut mid-word | Alien Studio / Arrange + Session | **fixed** 3bda7eb |
| P12 | Low | Classic/Studio Dark guard: accent vs state.warn ΔE 19, automation vs state.record ΔE 12 (< 20) | `ui_theme_get` | **left**: a palette call for the theme owner (automation red and record red are close by design in Live too) |
| P13 | Low | Rack title (track name, right of "+ Shaper") clipped without an ellipsis in narrow racks | Alien Studio layout | **left**: layout-kit text has no ellipsis mode yet (needs a `Opts.ellipsis` in `layout/kit.zig`) |
| P14 | Low | Alien Studio layout: the Tool editor area (right third) is empty until a device tab is clicked | `after-alien-studio-layout.png` | **left**: could follow the rack's first device; a design call for the Alien Studio owner |
| P15 | Low | Web: "+ Return", sends, automation record and EQ solo say "Not in the web build yet" | src/web/main.zig | **left**: web feature gaps, not polish |

Checked and fine:
- **Stale state**: 0 differences after visiting every look × layout and returning, at 1024, 1440 and 1800 (after P2/P3).
- **Hit targets**: no interactive node under 12 pt in any combination; the remaining "overlaps" are divider/corner grab zones on area edges and device tabs carrying their bypass dot (by design).
- **Interactivity per look** (`ux_pass.py`, 43–54 nodes each): no crash, every edit undid exactly, Tab focus walked 30 distinct nodes in every look, cursors correct; the remaining flags are expected no-ops (Play/Stop/ruler with `--no-audio`, clicking an open divider, an already-selected tool) or nodes that moved because the click added a row.
- **Frame cost**: all looks hold 120 Hz on 200 tracks.

| look | fps | CPU p50 / p99 ms | GPU ms | instances mean |
|---|---|---|---|---|
| Classic | 119.9 | 2.77 / 4.15 | 1.27 | 22 660 |
| Console | 119.9 | 1.60 / 3.81 | 1.80 | 6 085 |
| Terminal | 119.9 | 1.52 / 3.67 | 1.68 | 5 914 |
| Field | 119.9 | 1.55 / 3.65 | 1.42 | 5 267 |
| Minimal | 119.8 | 1.57 / 3.84 | 1.42 | 5 311 |
| Alien Studio | 120.0 | 2.94 / 4.33 | 2.42 | 22 866 |
| Alien · Abyss | 119.9 | 2.08 / 4.07 | 2.40 | 22 820 |
| Alien · Daylight | 120.0 | 2.11 / 4.08 | 2.42 | 22 824 |
| Studio Dark | 119.9 | 2.12 / 4.17 | 1.25 | 22 653 |
| Studio Light | 120.0 | 2.28 / 4.43 | 1.22 | 22 659 |

(The framed looks draw ~4× fewer instances: their waveform styles are lighter. Alien Studio's glass is the heaviest GPU cost, 2.4 ms offscreen.)

## 3. Web build (`zig build web`, built-in browser)

Works: boot, Classic look, transport, ⌘K, the Classic/Console toggle, WebGPU rendering, no console errors.
Was broken and is fixed on this branch: P4 (only one workspace, only two looks), P5 (stale Return),
workspaces lost on reload. After the fixes: all three workspaces as tabs, every look in ⌘K
("Look: Field" etc.), Alien Studio switches its look with its workspace, the active workspace
survives a reload (`shots/web-alien-studio.png`).

Still not working on the web (reported, not fixed): "+ Return", sends, automation record and EQ solo
("Not in the web build yet"); plug-ins, MCP and collaboration are desktop-only by design. Note for
anyone automating the page: it reads typing from `keydown`, so tools that insert text without key
events (the browser tool's `type`) type nothing; real keys work.

## 4. Before / after (`docs/ux/shots/`)

| before | after | |
|---|---|---|
| `before-1024-classic.png` | `after-1024-classic.png` | P2 + P3: arrangement visible, tabs out of the transport |
| `before-alien-studio.png` | `after-alien-studio.png` | P1 Lagoon |
| `before-daylight.png` | `after-daylight.png` | P1 Daylight |
| `before-field.png` | `after-field.png` | P8 names in skinned looks |
| `before-studio-light.png` | `after-studio-light.png` | P7 dark display wells |
| `before-alien-studio-layout-classic.png` | `after-alien-studio-layout.png` | Alien Studio layout, P1 + P11 |
| — | `web-alien-studio.png` | P4 web |
| — | `sheet-1440-{3daw_default,arrange_session,alien_studio}.png`, `sheet-1024-3daw_default.png` | every look per layout (row order: Alien Studio, Abyss, Daylight, Classic / Console, Field, Minimal, Studio Dark / Studio Light, Terminal) |

The `before-*` shots use a synthetic demo (tone clips draw as ▶ rows in Field's terrain style, which is
the look working as designed, not a bug).

## 4b. After merging main (fl-pt layouts df5612b, 3die look 8617b6d)

**One tab-overflow design** (merge e280029): `claude/fl-pt-layouts` had added a "+N" chip for tabs
that do not fit, this branch a shrink-first plan. Merged into one plan (`areas_view.plan`), used by
the layout, the drawing and the MCP tree:

1. full labels;
2. every tab shrunk (≥ 56 pt, labels cut with "…"): with all five shipped presets open, 1440 pt
   shows every tab this way;
3. the active tab plus the others that still fit, the rest behind the **"+N" chip**
   (`workspace.more`), whose menu reaches every tab and has "Save workspace as user preset";
4. last, the D77 look toggle and the "+" button give way (both stay reachable: ⌘K/MCP, the chip's
   menu). At 1024 pt this is the "Arra… +4" state.

The click-to-cycle on the active tab is gone; the chip replaces it. MCP ids `workspace.tab.*` and
`workspace.more` are unchanged. The 3die status line is kept and, like the view label, stops before
the look toggle and the tabs. `fl_pt_test` now checks the chip at 1024 pt (1440 pt shrinks instead).

**Size matrix again**, now 5 layouts × 16 looks (the six 3die looks included) × 1024 / 1440 / 1800 pt:
nothing stale after switching anywhere; no interactive node under 12 pt except below.

| finding | status |
|---|---|
| Edit + Mix: the edit bar's track name ran into "Grid 1/4" (every look, every size) | **fixed** (edit_ui) |
| Edit + Mix: clip-gain lines are 120×8 pt targets (`arrangement.clip.N.gain`) | left: a thin line by design (Pro Tools-style); a hit-slop like F9 would help, for the fl-pt owner |
| Patterns + Playlist at 1024 pt: the floating step sequencer (preset size) covers ~⅔ of the window | left: floats could scale with the window; for the fl-pt owner |
| Edit + Mix / Patterns + Playlist: `time_ruler` / `step_seq` listed visible with size 0 | left: tree honesty, for the fl-pt owner |
| 1024 pt, Arrange + Session / Alien Studio: `device_panel` tree bounds run ~84 pt past their area (drawing is clipped correctly) | left: tree bounds only |
| 3die-paper: tool colours on its light display wells 2.3–2.9:1 (guard) | left for the 3die thread (same cause as Studio Light, P7) |

## 4c. Polish-2 (branch `claude/polish-2` from 00c2057)

**The web build is in `zig build test`.** The wasm always compiles; with Node on PATH,
`scripts/web-smoke.mjs` (also `zig build test-web-smoke`) checks every wasm import against the
page's `3daw.js` (envImports + libc: a new `extern fn` without a JS twin breaks the page at load),
then boots the module headless with file-backed libc stubs: `web_init`, frames draw instances,
every shipped preset is a tab, ⌘K "field" + Return switches the look, a workspace switch, no
panic, no error logged.

**The findings left for their owners, fixed:**

| finding | fix |
|---|---|
| Edit + Mix clip-gain line 120×8 pt, gain points 8×8 | 12 pt grab zones (drawing unchanged) |
| Patterns + Playlist floating step sequencer covered ⅔ of a 1024 window | preset floats fit the window (`areas_view.fitFloats`, with `View.fitSizes`) |
| `time_ruler` / `step_seq` listed visible with size 0 | they carry the area body's bounds |
| `device_panel` 84 pt past its area at 1024 (nine device tabs stretched the panel) | panel pinned to the area, title row clips |
| 3die Paper Data: tool orange/yellow 2.9 / 2.3:1 on its white wells | #d05600 / #a08600 (4.2 / 3.6:1) |
| 3die Paper Data: clip titles too light on very pale clips | title ink measured on the real clip fill at 4.5:1 (`skin.legibleAt`) |

**New since the first pass, checked:** the six 3die looks (incl. the ⌘K orb launcher), the analysis
devices (vectorscope, correlation, spectrum, loudness, stereo width), Patterns + Playlist and Edit +
Mix, take lanes and automation lanes, and the right-click menus as list and radial: 5 layouts × 16
looks × 5 states (base, ⌘K, list menu, radial menu, analysis track selected) × 1024 / 1440 / 1800 pt
(`looks_pass.py --scenes cmdk,ctx_list,ctx_radial,analysis`). Found and fixed, by impact:

| # | impact | finding | fix |
|---|---|---|---|
| Q1 | **High** | **`ui_get_tree` returned invalid JSON** whenever a Loudness device read silence (`"range":-inf`); every MCP client and the looks pass failed on the whole tree | non-finite analysis readings written as 0 / -200 dB; test feeds inf/NaN to every analysis device |
| Q2 | **High** | **Radial menu ran off the window** near an edge: "Add MIDI track" cut at the right edge | the ring's centre keeps its widest pill inside the window; test at three edges |
| Q3 | Medium | Analysis devices at narrow widths: "no signal…" overprinted the scope's L/M/S letters and the correlation readout, cut mid-word in the spectrum; "PHASE CORRELATION" clipped | hint centred on a plate in the visible well, short form when narrow; label ellipsis |
| Q4 | Low | 3die looks at 1024: the look name under the 3DAW tag ran under Play | ellipsis before Play |

Matrix result after the fixes: 1 200 states per size × 3 sizes, no node outside the window (other than the rack's scrolled devices), none under 12 pt, none of size 0, no MCP error, no theme guard warning for text or tools, nothing stale after switching back (the analysis scene restores the selection it changes). Checked and fine: list menus at every size (they open inside the window), take lanes (Promote,
Flatten, +, ×) and the automation lane in every look, the orb launcher (it shows when there is room
beside the palette and hides at 1024 pt, as designed), theme guard warnings (none left for text or
tools in any look).

## 4d. Polish-3 (branch `claude/polish-3` from 0c9c1c7, the instruments merge)

**Scope:** everything new since polish-2, checked in every look, the six 3die variants included:
- Tune: modes, the graph editor, and Tune inside the Alien Studio skin;
- Sampler, Drum Rack, and the Specimen synth with its orbs;
- bounce / freeze / stems: these are ⌘K actions with typed arguments, not dialogs;
- the Session view;
- MIDI depth: the piano roll with per-note bend, pressure and timbre;
- collab presence and chat;
- radial menus, now the default (D89).

`looks_pass.py` now builds a demo with:
- Sampler, Drum Rack and Specimen tracks with notes and per-note expression;
- a Tune analysis on the Vox clip;
- two Session scenes.

Its new scenes are `tune`, `sampler`, `drumrack`, `specimen`, `session` and `chat`. `--shot-looks` limits screenshots to some looks, to save disk. The matrix ran 5 layouts × 16 looks × 10 states (base, ⌘K, radial menu, analysis, the six scenes above) at 1024 / 1440 / 1800 pt: 800 states per size. `ux_pass.py` poked every interactive node pattern with the Drum Rack, Sampler, Specimen and Tune (Vox) tracks selected.

Found and fixed, by impact:

| # | impact | finding | fix |
|---|---|---|---|
| R1 | **High** | **Alien Studio at 1024 pt: the EQ display ran 125 pt past its area** into the Tool editor; the EQ painter clipped to its own graph rect only | `draw.Emitter.bound`: an outer clip every primitive is cut to; the EQ display sets it to its area's clip (unit test) |
| R2 | **High** | **Alien Studio at 1024 pt: the Organism action row overflowed**: "Motion on" covered Replant and the Morph slider | the row is responsive: the chip compacts, then the buttons shrink to 75 %, then the chip gives way (motion still follows the look); the Morph label ellipsizes |
| R3 | **High** | **⌘K "Export stems" / "Export mixdown" (and every path action) closed silently** when run without a path; the error was logged at debug level only | the status line says "Export stems needs a path: type it after the name (…)"; app test |
| R4 | Medium | Tune graph: notes and their edge handles were 6–16 × 9 pt targets | at least 12 pt hit boxes, the blob drawn at its real size inside |
| R5 | Medium | Tune above its graph, in a narrow tool area: three squeezed columns ran values into the next names ("ChromFormant", "Retune speec") | enough rows that every column keeps its 160 pt; columns clip |
| R6 | Medium | Drum Rack: pads ignored the look's chip shape (square, unframed in Console / 3die); pad parameter bars were 9 pt, and 2 pt wide in a narrow panel | pads wear `shapeOf(.chip)` with a neon frame in framed looks; bars 12 pt tall, at least 36 pt wide (the column clips) |
| R7 | Medium | A device grid in a tool area (D67) lost its last row to a 10 pt sliver; Reverb's Hold / Mid Q / Out bars were 10 pt | the tool area's 12 pt inset is counted; Reverb bars 12 pt |
| R8 | Medium | Specimen at 1024 pt: A, B and the live orb piled up in the ~80 pt display the columns leave; the readout was cut mid-word | orb radii follow the width too; the readout ellipsizes |
| R9 | Low | Sampler: "Drop audio here: each file becomes a zone" cut to "Drop audio he" in a narrow zone map | short form "Drop audio" when narrow, ellipsis below that |
| R10 | Low (MCP) | `ui_click` on a track row cut by the arrangement's bottom edge clicked the device panel below it (the row was "visible") | the row scrolls in first; windowed test (`test-app-ui`) |
| R11 | Low (MCP) | Nodes with no area (`transport.status` when empty; ruler / divider in the Session view) were listed visible | a node of size 0 is listed invisible |

**Checked and fine:**
- The Session view in every look: clip slots, scenes, Stop All, Capture.
- The chat panel and the Sharing chip: legible in every look, the 3die variants and Terminal included.
- The piano roll with per-note expression in Classic, 3die Paper and Alien Studio: notes, velocity lane, toolbar wrap.
- ⌘K freeze / bounce: they say "Select a track first" without a selection.
- Radial menus, which open inside the window at every size.
- The Tune graph in the Alien Studio tool editor.
- The Specimen orbs and the Sampler zone map at 1440 / 1800.

`ux_pass` found no dead control, undo failure, wrong cursor or error in the Drum Rack pads and pad parameters, the Sampler zones, the Specimen orb, or the Tune / Reverb bars. It only flags the rack's 12 pt bars as under 16 pt, as everywhere in the rack.

**Matrix result after the fixes:** at 1024 pt (the final run): 800 states, no node outside the window, none under 12 pt, none of size 0, no theme guard warning. The only MCP errors were Alien Studio's `tune` scene: its arrangement strip is 37 pt tall at 1024, smaller than one track row; R10 now scrolls the row in. At 1440 / 1800 pt (the run before R1, R2, R7 and R8): no MCP error, no theme warning, and nothing under 12 pt except the Reverb bars (R7). The stale entries after switching back are the device tab the `tune` scene leaves selected, which is expected. The 1440 / 1800 rerun after the last fixes was stopped for the usage budget.

Before / after (`docs/ux/shots/polish-3/`): Alien Studio at 1024 pt,
[before](shots/polish-3/alien-studio-1024-before.jpg) / [after](shots/polish-3/alien-studio-1024-after.jpg),
and [after in 3die](shots/polish-3/alien-studio-3die-1024-after.jpg); the Drum Rack in [Console](shots/polish-3/console-drumrack-1024.jpg), chat in [Field](shots/polish-3/field-chat-1024.jpg) and the Session view in [3die Paper](shots/polish-3/3die-paper-session-1024.jpg), all at 1024 pt.

## 5. Rerun

```bash
zig build -Doptimize=ReleaseSafe
./zig-out/bin/3daw --no-audio --no-plugin-scan --port 7610 --size 1024x640 --prefs /tmp/3daw-prefs &
python3 -I scripts/looks_pass.py --port 7610 --out /tmp/looks/1024     # report.md + sheets
python3 -I scripts/ux_pass.py --url http://127.0.0.1:7610/mcp --per-kind 1 --out /tmp/ux
zig build bench-ui -- --seconds 4 --theme field
zig build web && python3 scripts/web-serve.py 8093
```

## 6. Notes and assumptions

- **Jorik's workspaces file was written by test instances.** The app saves
  `~/Library/Application Support/3DAW/workspaces.zon` on shutdown. Before `--prefs` existed, my test
  instances rewrote it; its active tab is now "Arrange + Session" (it was "3DAW Default"), and it holds
  `bottom_devices = 570` (present before this pass; with P2 it is fitted on load). I did not edit the
  file; switching tabs once in the app sets it back.
- Alien Studio (D78) stays Frutiger Aero: glossy glass, bubbles, sky, but the glass is a deeper navy
  so white text reads. If Jorik wants the lighter glass back, the alternative is dark text on light
  glass in that look.
- Studio Light keeps dark display wells (as many light-mode audio tools do), not light ones with
  darker neons.
- On a 1024 pt window the D77 look toggle leaves the bar; it stays in ⌘K ("Toggle look"/"Look: …")
  and MCP, which D77 also names as ways to switch.
- `zig build test`: 454 passed, 11 skipped before the merge; 491 passed, 11 skipped after it (green), run with `perl -e 'alarm 1500; exec @ARGV'`.
- Polish-2: `zig build test` 512 passed, 12 skipped, web smoke included (green).
- Polish-3: `zig build test` 615 passed, 15 skipped, 87/87 steps (green), capped with `alarm 2700`.
- Polish-3 assumption: in a very narrow Organism area the motion chip gives way, not the Morph slider. Motion is a look preference that also follows reduce-motion, while Morph is a performance control.
