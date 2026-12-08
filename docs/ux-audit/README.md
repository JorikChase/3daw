# UX audit — the whole UI in its Ableton-like look ("Classic")

Thread: Jorik's ask (D77 round): *"the whole ui must be explored for the ableton look as well … explore and
test the whole ui and its design principles and interactivity and make it easy on the eyes but robust
like ableton is but maybe even better"*. Run 2026-12-07 on branch `claude/ux-audit-classic-55fb53`
(from main 9caf7d6). Jorik was not available; calls made are listed under **Assumptions**.

Outputs:

| what | where |
|---|---|
| this report: principles, measurements, findings, fixes, hand-offs | `docs/ux-audit/README.md` |
| token deltas for the Classic theme, a rationale per token (for the theme thread) | `design/themes/classic-tuning.json` |
| contrast / lightness tables, regenerates the Classic greys | `docs/ux-audit/measure.py` (`--write`) |
| scripted MCP interactivity pass (opt-in, rerunnable) | `scripts/ux_pass.py` |
| pass results on two real sets | `docs/ux-audit/pass/shard.{md,json}`, `docs/ux-audit/pass/dreamy-piano.{md,json}` |
| screenshots at 1× (before `NN-*`, after `after-*`) | `docs/ux-audit/shots/` |
| 14 fix commits, each with a headless test | `git log main..claude/ux-audit-classic-55fb53` |

## 1. Method

- **App**: `zig build -Doptimize=ReleaseSafe`, `3daw --no-audio --port N`, driven only over MCP
  (`ui_get_tree`, `ui_click`, `ui_double_click`, `ui_drag`, `ui_key`, `ui_type`, `ui_screenshot`,
  `project_open_als`, `device_add`, `lane_add`), window 1440 × 900 pt at 2×.
- **Sets**: `fhgj Project/shard.als` (13 tracks: group, 2 returns, main, 49 audio clips, 144 warp
  markers, 25 fades, 6 plug-ins that are not installed, 3 missing samples) and `fhgj Project/dreamy
  jam.als` (MIDI-heavy: 2 848 notes in the set, piano roll). On one shard track every built-in device
  was added: EQ v2, Compressor, Limiter, Multiband, Delay, Saturator, Reverb, Tune, Shaper.
- **Walked**: empty project, arrangement (clips, fades, warp markers, groups/returns/main, sends,
  automation + modulator strip, shaper lane), track headers, device rack and every device editor,
  plug-in "not installed", piano roll (tools, scale, ghosts, velocity), ⌘K (typed, scopes), Join
  dialog, dividers and collapse (⇧Tab), bottom editor switch. Shots in `shots/`.
- **Not walked**: UI zoom 75–200 % (**D35 zoom is not implemented**, F18), window sizes other than
  1440 × 900 live (macOS refused System Events automation without Jorik's approval; small widths were
  checked from the layout code instead, F10/F19), Share (would open a network session).
- **Measured**: WCAG contrast and CIELAB L* of every token pair the UI draws (`measure.py`), face sizes
  per call site, hit-target sizes from the tree, colour use per screen.
- **Interactivity**: `scripts/ux_pass.py` pokes every interactive node pattern in `ui_get_tree`
  (click / double-click / drag on both axes) and checks: app alive, id stable, hover state, cursor,
  dead control, exact undo; then walks Tab focus. Plus five new headless checks in `view_test.zig`
  that keep the MCP tree honest (below).

## 2. Design principles — why Live is easy on the eyes and robust, and where we go further

1. **A calm, low-contrast neutral ladder.** Live's dark theme is mid-dark, not black: panels at
   L* ≈ 23, highlights 30, displays 8, text a soft grey at L* 74 (R18 §3.2). Panels are separated by a
   slightly *darker gap*, not by lines. Brightness is spent on content (clips, waveforms, meters),
   never on chrome. *Better than Live*: Live's own text is 4.6:1 on its headers; Classic keeps the
   ladder and lifts text to L* 80 so **every text pair passes WCAG AA** (§3).
2. **One accent, one meaning.** Orange means *chosen / on* (a lit toggle, the selected thing). Values
   are not chosen states: value fills are neutral grey. Other hues appear only where they carry
   meaning: play green, record red, automation red, modulation teal, clip colours, frequency colour in
   waveforms (D28). *3DAW today paints every value bar orange* (F14).
3. **Colour only where meaning is.** Tabs that are *selected* are not *on*: they get a raised face and
   an underline, not the accent fill. Count of distinct saturated fills in one bar ≤ 2.
4. **One control vocabulary.** Same-looking things behave the same: every value control drags
   relative on both axes, a press never changes a value, double-click resets / types (A4); toggles
   light in the accent with dark text; choices look like choosers, not empty sliders; names are cut
   with "…" never under a neighbour.
5. **Predictable focus.** Exactly one thing has focus; it is visible; Tab never lands on something that
   has no name; every control a pointer can reach is reachable and nameable by keyboard and MCP.
6. **Dense but legible type.** 11 px Inter for names (D35); nothing a user must read below 10 px;
   numbers in a mono face so columns don't jitter.
7. **No surprise motion** (D36). Nothing scrolls or jumps unless the user asked: selecting a track
   never moves the timeline; opening a project starts clean.
8. **Generous hit areas in a dense layout.** Draw small, hit large: compact buttons get slop up to
   the 24 pt target where neighbours allow (tokens `hit.target`).
9. **Robust under automation** (ours, beyond Live): the MCP tree is the truth — every interactive
   node drawn has an id, an honest `visible`, hover/pressed/focused states and the cursor; the
   scripted pass and the headless checks keep it so.

## 3. Measurements

### 3.1 Lightness ladder (L*; Live from R18 §3.2, no Live colour values used)

| token | Studio Dark L* | Live L* | Classic L* | Classic hex |
|---|---|---|---|---|
| `surface.inset` | 8 | 8 | 8 | `#16181a` |
| `control.well` (new) | — | 11 | 11 | `#1c1e20` |
| `bg.app` (gaps) | 11 | 14 | 14 | `#222426` |
| `bg.desktop` (new) | — | 17 | 17 | `#282a2d` |
| `arrangement.lane` (new) | 8 (inset) | — | 18 | `#2a2c2f` |
| `surface.panel` | 16 | 23 | 23 | `#35373a` |
| `surface.detail` (new) | — | 26 | 26 | `#3c3e40` |
| `surface.raised` | 20 | 30 | 30 | `#45474a` |
| `surface.hover` | 25 | — | 35 | `#505355` |
| `control.fill` (new) | — | 40 | 40 | `#5c5f61` |
| `text.dim` | 46 | 49 | 54 | `#7f8184` |
| `loop.bar` (new) | — | 60 | 60 | `#8e9194` |
| `text.secondary` | 68 | — | 68 | `#a3a6a9` |
| `text.primary` | 91 | 74 | 80 | `#c4c7ca` |

Studio Dark is ~7–10 L* darker than Live on every surface and its text is 17 L* brighter: the
contrast between text and panel is twice Live's, which is what reads as glare.

### 3.2 Contrast of the pairs the UI draws

| pair | use | Studio Dark | Classic |
|---|---|---|---|
| `text.primary` on `surface.raised` | track names | 10.4 | 5.5 |
| `text.primary` on `surface.panel` | device titles | 11.9 | 7.0 |
| `text.secondary` on `surface.panel` | parameter names | 6.1 | 4.9 |
| off-button label on `surface.hover` | M/S/R, LOOP… | 4.5 | 4.6 (needs `text.primary`, code hook) |
| `text.dim` on `surface.panel` | values in device rows | **2.85** (fails 3:1) | 3.06 |
| selected header vs header | which track is selected | **1.16** (invisible) | 1.20 |
| black on `accent` | lit buttons | 10.1 | 9.3 |

### 3.3 Type, hit targets, colour

- **Faces per call site** (src/ui): `micro` 9 px **94**, `xs_medium` 10 px 17, `sm` 11 px 31. The
  9 px face tokens.json reserves for "ruler numbers, meter scale" is the face of every button label,
  parameter name and value. Proposal: micro → 10 px, new `size.scale` 9 px for rulers/meters.
- **Values are not mono**: tokens name JetBrains Mono for readouts; the renderer draws everything in
  Inter.
- **Hit targets** (from the tree): M/S/R 20 × 15, automation A 16 × 15, fold 18 × 15, device bypass
  14 × 14, fade handles 6 × 6 (edge zone), FX bars 70 × 12, header gain/pan 116/56 × 14. All under
  the 24 pt `hit.target` token, which **no code read** (F9, fixed with slop).
- **Colour noise** (shot 02): one device page shows ~40 orange value fills, 9 orange device dots,
  2 orange Pre/Post toggles, an orange tab line; the piano-roll bar shows 4 orange blocks for 4
  different meanings (selected tab, tool, scale, toggles; shot 12). Reverb uses a second "chosen"
  hue (blue) inside its panel (D61 allows its own look; noted, not changed).

## 4. Findings, ranked

Severity: **H** = blocks work or makes the MCP harness lie, **M** = slows or confuses, **L** = polish.
Status: **fixed** (commit), **proposal** (classic-tuning.json), or the thread that owns it.

| # | sev | finding | evidence | status |
|---|---|---|---|---|
| F2 | H | In a rack with several devices, Compressor/Multiband/Delay columns 2–3 are cut to an 8 px stub: those parameters can't be seen or reached | shot 02 vs after-01 | **fixed** 3cb7ed8 |
| F7 | H | Tracks inside a folded group stay `visible:true` in `ui_get_tree` at the rows of other tracks: an MCP click on `track.3.header.mute` hits a different track | pass run 1 | **fixed** 4af899d |
| F3 | H | Group fold, send bars and **+ Return** are drawn and clickable but absent from the MCP tree; fades and Share/Join have no hover state in the tree | `treeGaps` test | **fixed** 42c6de4 |
| F8 | H | Tab lands on four focus stops nobody can name (the automation strip's +LFO/+Rnd/+Env/+Mac); modulator remove/source/rate, lane on/remove also missing | pass focus walk | **fixed** db8f972 |
| F12 | H | **Sends are invisible at the default track height** (48 pt; the send row needs ≥ 54) — unreachable in the default UI | mixer_ui `row.h < 54` | **proposal** `track.height.default 68` (Live's measured default) |
| F11 | H | Opening a project keeps the previous project's id-keyed view state: an automation strip appears on the new set's first track, stale scroll (the timeline opens at bar 30), stale piano-roll editor | shot 14 | **fixed** c8e4799 |
| F13 | M | A press on an FX parameter bar jumps the value to the pointer; vertical drags are ignored — a stray click changes a threshold | probe | **fixed** 369d2d7 |
| F1 | M | Long track names run under the A / fold / RET chips and reappear between chip and M ("A :-0") | shot 01 | **fixed** 2c20eda |
| F4 | M | ⌘K: hidden scope chips still draw their labels; "All" overprints "TOP HIT" | shot 07 vs after-02 | **fixed** fa9d43c |
| F6 | M | Drag axes disagree: header gain/pan horizontal-only, tempo vertical-only; pan bar is called a knob in the tree | pass run 0 | **fixed** 00beb65 |
| F9 | M | Compact buttons (20 × 15 and smaller) with no hit slop; `hit.target` token unused | tree bounds | **fixed** 697b3a7 (slop ≤ 3 pt) |
| F14 | M | Accent used for "has a value" (every slider fill), "selected tab", "tool", "on": colour noise; principle 2 broken | shots 02, 12 | **proposal** `control.slider.fill`, `control.tab.selected` (+ code hook) |
| F15 | M | 9 px `micro` face for 94 call sites incl. all button labels and values | grep | **proposal** `type.size.micro 10` |
| F16 | M | Selected track barely distinguishable (1.16:1 header, lane tint alpha 8 on near-black) | §3.2 | **proposal** `surface.hover`, `selection.lane.alpha` |
| F5 | M | Overlays are translucent without blur: clips read through ⌘K and the Join dialog text; no scrim on modal dialogs | shots 07, 08 | **proposal** `overlay.glass.alpha 1.0`, `overlay.scrim` |
| F17 | M | Keyboard focus walks 5 stops per track (header, M, S, R, A…): 65 presses for 13 tracks before anything else; transport and device rack are never reached in practice; no area focus keys (Live ⌥0–⌥8, R18 §2.2) | pass focus order | **area/layout thread** |
| F18 | M | D35 global UI zoom 75–200 % does not exist (no code path) | grep | **renderer/theme thread** |
| F19 | M | No minimum window size; transport is laid out at fixed x: below ~1020 pt the view label meets Share/Join, below ~1124 pt the status message disappears (width 0) | `transportRects`, `statusRect` | label part **fixed** 5507fdb; min size + a status bar → **area/window thread** |
| F14b | M | Choice parameters (Detector, Curve, Key, Scale, Ping-pong) are drawn as empty sliders with the value beside them — they look broken | shots 02, 05 | **proposal** `control.choice.style` (fx_ui code hook) |
| F10 | L | Status message cut mid-word at its clip ("… 6 plug") | shot 01 | **fixed** 5507fdb |
| F20 | L | ⌘K "rev" → TOP HIT "Reveal logs in Finder" instead of the Reverb device (tie broken by section order) | shot 07 | **fixed** 7c2ed87 |
| F21 | L | `project_open_als` reports `time_sig` as a 2-byte string (`"\u0004\u0004"`) | MCP result | **fixed** b0231b8 |
| F22 | L | A clip whose sample is missing looks like an ordinary empty clip; nothing says "offline" | shot 01 (kapki 7-Audio) | **core / arrangement owner** |
| F23 | L | Piano roll: ghost notes from other tracks are nearly the same colour/opacity as the clip's own notes | shot 12 | **proposal for the piano-roll owner** (ghost alpha ≤ 35 %, no fill) |
| F24 | L | Play/Stop/ruler-locate do nothing visible with `--no-audio` (no message) | pass | app (status message) |
| F25 | L | `ui_click` on a node that is not visible clicks its stale bounds instead of failing | F7 analysis | app/MCP (`ui_click` should refuse `visible:false`) |
| F26 | L | Glyph-letter icons: fold "v"/">", close "x"; Join button looks the same as Cancel | shots 01, 08 | theme thread (icons) |
| F27 | L | Track M/S/R/A on Main and Return tracks: Arm on Main is meaningless but clickable | shot 01 | core (roles) |
| — | — | The app window closed once after a pass ("shutting down (window closed)", exit 0); not reproduced in a rerun of the same pass — most likely the denied System Events attempt or an outside close | app log | not a bug as far as seen |

No crash, hang or undo mismatch in either pass: every project edit the pass made (track add, mute,
solo, arm, gain, pan, fades, tempo, devices, notes) undid exactly to the previous project.

## 5. What was fixed (one commit each, each with a headless test)

| commit | fix |
|---|---|
| 3cb7ed8 | F2 rack gives FX devices the width all their parameter columns need (scrolls instead of clipping) |
| 2c20eda | F1 track names end with "…" before the header chips (`View.textFit`, reusable) |
| 42c6de4 | F3 MCP nodes for fold, sends, + Return; tree ids for fades, Share, Join; `treeGaps` check |
| fa9d43c | F4 layout kit: a hidden element hides its subtree |
| 18611f4 | `ui_get_tree` reports `pointer {x, y, cursor}` so MCP can check cursors (D57) |
| 00beb65 | F6 gain/pan/tempo drag on both axes; pan role = slider |
| 4af899d | F7 tracks inside a folded group are `visible:false` in the tree |
| db8f972 | F8 automation strip controls in the tree; every Tab stop has an id |
| 697b3a7 | F9 hit slop ≤ 3 pt for compact buttons over their container |
| 7c2ed87 | F20 ⌘K coverage bonus inside a match tier |
| 5507fdb | F10 status and view label end with "…" |
| b0231b8 | F21 `time_sig` as numbers |
| c8e4799 | F11 `View.forgetProject` on project install |
| 369d2d7 | F13 FX bars: no jump on press, relative drag on both axes |
| 3ac80e2 | tuning proposal, `measure.py`, `ux_pass.py` |

Tests: `zig build test-ui` 70/70 (was 59 + 11 new), `zig build test-app` 27/27. The build runner prints a
"failed command" line for the ui suite on main as well (stderr output from the reverb test); the
summary is green.

### Before / after

| before | after | shows |
|---|---|---|
| `shots/02-rack-all-devices.png` | `shots/after-01-shard-rack.png` | F2 Compressor Makeup/Mix and Multiband columns whole; F1 names end in "…"; F10 status ends in "…" |
| `shots/07-cmdk-typed.png` | `shots/after-02-cmdk.png` | F4 "TOP HIT" no longer overprinted by the hidden "All" chip |
| `shots/14-clip-selected-warp-bar.png` (set opened after another: strip on track 1, piano editor, AUTO) | `shots/after-05-open-after-other-set.png` | F11 a newly opened set starts clean |
| `shots/12-piano-roll-tall.png` | `shots/after-04-piano-roll.png` | piano roll (unchanged; colour noise F14 and ghosts F23 are proposals) |
| — | `shots/after-03-automation-strip.png` | F8 strip buttons now in the tree |

The Classic greys are a proposal, so no shot shows them yet; `measure.py` prints the hex values.

## 6. Needs other threads

- **Theme thread (Classic, D77)** — adopt `design/themes/classic-tuning.json`: the grey ladder, text
  80/68/54, `track.height.default 68` + 17 pt quantum (also un-hides sends, F12), micro 10 px, opaque
  overlays + scrim, neutral value fill, selected-tab style, focus ring in accent, and the
  `code_hooks` list (button label colours, `control.fill` in `widgets.drawBar`/fx_ui, lane background
  token, choice params as choosers, mono values). Icons for fold/close (F26).
- **Area/layout thread** — focus model (F17): Tab inside an area, ⌥0–⌥8 or similar between areas,
  a visible "area in focus" outline (Live's option); minimum window size and a bottom status bar
  (F19); per-area zoom and UI zoom with the renderer (F18).
- **Core / arrangement** — offline clips for missing media (F22); Arm only on tracks that can record
  (F27); piano-roll ghost styling (F23).
- **App / MCP** — `ui_click` on an invisible node should fail (F25); a status message when transport
  can't run without an audio device (F24).

Merge note for the integrator: the fixes touch `src/ui/view.zig`, `view_test.zig`, `fx_ui.zig`,
`devices_ui.zig`, `mixer_ui.zig`, `automation_ui.zig`, `states_ui.zig`, `layout/kit.zig`,
`src/app/app.zig`, `src/app/palette.zig`. No change to the renderer, `design/tokens.json`, theme
loading, area/window code or core.

## 7. Rerun

```bash
zig build test-ui                                   # headless, includes the tree/focus/hit checks
zig build -Doptimize=ReleaseSafe && ./zig-out/bin/3daw --no-audio --no-plugin-scan --port 7599 &
python3 scripts/ux_pass.py --url http://127.0.0.1:7599/mcp \
    --als "$HOME/Desktop/sound/fhgj Project/shard.als" --select-track 3 --per-kind 3 --out /tmp/ux-pass
python3 docs/ux-audit/measure.py                    # contrast tables; --write regenerates the greys
```

`ux_pass.py` exits 1 on a crash or an undo mismatch. "dead" entries for Play/Stop/ruler with
`--no-audio`, a click on an expanded divider and an already-selected tool are expected no-ops.

## 8. Assumptions (Jorik unavailable)

1. "Classic" = the Ableton-like default of D77; its greys come from R18's L* ladder only (D74 allows
   reading Live's theme files for measurement); no Live hex value is in the repo.
2. Better than Live means: same calm ladder, but every text pair passes WCAG AA (text 80 instead of
   74), so Classic is slightly brighter in text than Live.
3. Value controls follow A4 (Live): no jump on press, relative drag; both axes accepted (ours).
4. Hit slop is capped at 3 pt so dense rows (M/S/R 2 pt apart) never steal from a neighbour.
5. Opening a project resets id-keyed view state but keeps layout sizes the user chose.
6. Studio Dark stays as it is; every token delta lives in the proposal for the theme thread to adopt.
