# D171 icon inventory (2026-12-13)

Every icon, glyph used as an icon, and logo that 3DAW draws or ships, grouped by current style.
Paths are relative to `src/ui/` unless they start with another top-level folder.

**How icons are drawn today.** The Emitter (`draw.zig`) has rounded `rect` (a disc when the radius is half the size), `triangle` (always points **right**; there is no down or left triangle, so down shapes are stacks of 1 pt rects), `segment` (anti-aliased line), `prim.shape` / `prim.arc` (skinned looks) and `text`. There are no image icons.

**Font atlas** (`text.zig`): Inter, ASCII + Latin-1/Ext-A + only `∞ − – — … • → ← ↑ ↓ ⌘ ⇧ ⌥ ⌃ ♯ ♭ ✓ ✕ ≈ ≤ ≥ ×`. Any other code point draws **nothing**, so these glyphs in use are **invisible today**: `▾ ▸ ▲ ▼ ★ ☆ ▤ ⌐ ⌫ ⏎ ↩ │` (the last is the text caret). `✓ ✕ ♯ ♭` are baked but unused.

## Style families

1. **Filled primitive solids** (most icons): transport play / stop / record, arm dot, metronome (two discs), capture MIDI (dot ring), collaborate heads, gear (disc + square teeth), workspace grid (2×2), every on/off dot (device, module, lane, preview, menu check), session slot glyphs, ruler markers, fold triangles, browser category and item icons, history nodes. Corner radius ranges from 0 to 6 with no rule.
2. **1–1.5 pt line icons**: the Live bar's follow, automation arm, back to arrangement, loop, locator chevrons, tempo nudge, punch in / out; browser category 1 pt box outlines; the history break mark.
3. **Letters in chips** (9 pt text): M / S / R, A (automation), T (takes), H / W (fit), I/O, LOOP / TAP / AUTO, x / × / + / − / < > « » << >>, "b#", "∞n", RET / MAIN, view-mode letters, "[x] screenshot".
4. **Unicode outside the atlas, blank today**: sort ▲▼, clip box fold ▸▾, module dropdown ▾, take rating ★☆, automation shapes ▤ ⌐, Delete ⌫, Return ⏎ ↩, text caret │.
5. **Glow / skinned shapes** (Console, 3die, Alien looks): palette orb, tri-chevron mark, glowing status dot.
6. **Bitmap faces**: 3DAW Dot (5×7, `die.zig`), seven-segment readouts (`prim.zig`).

## Same meaning, drawn differently

| meaning | variants |
|---|---|
| play | triangle in `text_primary` (Classic) vs `state_play` (Console, Live bar), 10×12 vs 9×12; triangle in a disc (pattern library); triangle in a box (session slot) |
| record / arm | red disc (Classic, Console) vs grey disc (Live bar); arm as letter "R" vs 7 pt dot; session record as a ring |
| stop | radius 1 vs 0; session clip stop 8 pt r1, empty slot 6 pt r0, pattern stop r1.5 |
| loop | the word LOOP / Loop vs the stroked loop glyph (Live bar) |
| automation arm | the word AUTO vs the envelope glyph |
| fold / disclosure | five: "v" / ">" text (`view.zig:3025`, `mixer_ui.zig:111`), circled triangle (`live_hdr_ui.zig:378`), triangle + rect stack (`live_browser_ui.zig:939`), two right triangles that never point down (`editors_ui.zig:300`), invisible ▸▾ (`clip_view_ui.zig:570`) |
| dropdown | rect-stack caret (`live_ui.zig:306`), right-pointing triangles (`editors_ui.zig:95`, `live_browser_ui.zig:829/754`), invisible ▾ (`magic_ui.zig:374`) |
| close / remove | "x" almost everywhere, "×" (`eq_ui.zig:792`); ✕ baked but unused |
| minus | "-" vs "−" |
| previous / next | "<" ">", segment chevrons (`live_ui.zig:549`), left arrow, « », << >> |
| on / off | device dot 8, module dot 7, lane ring 12, shaper box, preview disc 14 |
| checked | 6 pt accent dot in menus; "[x]" / "[ ]" words in the report form |
| start / end markers | right triangles (arrangement) vs "S" / "E" flags (clip view) |
| playhead | flag rect (`view.zig:2887`) vs a "down" triangle that renders pointing right (`live_ui.zig:631`) |
| key | ASCII "b#" though ♭ ♯ are in the atlas |

## Icons (by place)

| id | meaning | where | current drawing |
|---|---|---|---|
| play | transport play | `view.zig:2752`, `console_ui.zig:45`, `live_ui.zig:389` | filled right triangle 9–10 × 12 |
| stop | transport stop | `view.zig:2755`, `console_ui.zig:48`, `live_ui.zig:392` | filled square 10, r 0–1 |
| record | transport record | `view.zig:2758`, `console_ui.zig:51`, `live_ui.zig:395` | disc 12 |
| session-rec | session record | `live_ui.zig:412` | ring 10 / 1.5 |
| arm | track arm | `view.zig:3046`, `live_hdr_ui.zig:422` | disc 7 / letter R |
| metronome | metronome | `live_ui.zig:360` | two 6 pt discs |
| capture | capture MIDI | `view.zig:630` | six 2 pt dots round a 3 pt dot |
| punch-in / out | punch | `view.zig:621` | 1.5×10 bar + 5×1.5 lead |
| nudge | tempo nudge − / + | `live_ui.zig:437` | three 1.5 bars |
| follow | follow playhead | `live_ui.zig:443` | bar + triangle + dot |
| auto-arm | automation arm | `live_ui.zig:450` | envelope polyline + two dots |
| back-to-arr | back to arrangement | `live_ui.zig:461` | left arrow, 1.5 strokes |
| loop | loop | `live_ui.zig:468`; "LOOP" `view.zig:2760` | open rectangle + arrowhead / word |
| tap | tap tempo | `view.zig:2772` | word TAP |
| overdub | session overdub | `live_ui.zig:397` | "+" |
| link | Ableton Link | `live_ui.zig:345` | word Link |
| key | scale awareness | `live_ui.zig:375` | "b#" |
| mute / solo | track | `view.zig:3032/3040`, `console_ui.zig:147`, `editors_ui.zig:539` | letters M S; Live layout: track number activator |
| automation | open automation | `automation_ui.zig:241` | letter A |
| takes | take lanes | `takes_ui.zig:66` | letter T |
| fold | track / group fold | `live_hdr_ui.zig:378` (+ four other variants) | circled triangle |
| track-menu | track menu handle | `live_hdr_ui.zig:401` | three 8×1 lines |
| settings | Settings menu | `presence_ui.zig:220` | disc + six square teeth + hole |
| workspace | workspace menu | `presence_ui.zig:199` | 2×2 squares |
| collaborate | share + join | `presence_ui.zig:177-182` | two discs + live dot |
| update | update waiting | `presence_ui.zig:193` | 6 pt accent disc |
| chat | chat / unread | `collab_ui.zig:242` | red pill with count |
| status | status severity | `view.zig:2805` | 6 pt disc |
| device-on | device on / bypass | `devices_ui.zig:465` → `layout/widgets.zig:113` | 8 pt disc |
| close | close dialog / float | `audio_prefs_ui.zig:87`, `presence_ui.zig:411`, `collab_ui.zig:499`, `areas_view.zig:1467` | "x" |
| remove | remove lane, take, module, band | `automation_ui.zig:302`, `takes_ui.zig:88`, `devices_ui.zig:711`, `eq_ui.zig:792` | "x" / "×" |
| add | add | `takes_ui.zig:93`, `editors_ui.zig:665`, `devices_ui.zig:913` … | "+" |
| minus | subtract | `clip_view_ui.zig:863`, `devices_ui.zig:911` … | "-" / "−" |
| back / forward | browser history | `live_browser_ui.zig:736` | "<" ">" |
| dropdown | dropdown field | `live_ui.zig:306` | rect-stack caret |
| submenu | has submenu | `ctx_menu.zig:1643` | right triangle 5×8 |
| check | menu item checked | `ctx_menu.zig:1640` | 6 pt dot |
| toggle | report form screenshot switch | `devtools/report.zig:197` | words "[x] screenshot" |
| sort | sort direction | `live_browser_ui.zig:935` | ▲ ▼ (invisible) |
| filter | browser filter | `live_browser_ui.zig:748` | three tapering bars |
| more | column options | `live_browser_ui.zig:821` | "…" in a pill |
| search | browser search | (field only) | none |
| rating | take rating | `takes_ui.zig:84` | ★ ☆ (invisible) |
| warning | plug-in missing | `devices_ui.zig:471` | "!" |
| lock | DNA lock | `lab_ui.zig:336` | "L" in a box |
| linked | linked copies | `takes_ui.zig:177` | "∞n" |
| preview | browser preview | `live_browser_ui.zig:918` | disc + dot |
| scene-launch / slot-launch / clip-stop | session | `session_ui.zig:201/254/280` | triangle; box + triangle; square |
| browser categories | all, sounds, drums, instruments, audio effects, MIDI effects, modulators, plug-ins, clips, samples, grooves, tunings, templates, packs, user library, current project, folder, add folder | `live_browser_ui.zig:947-1015` (`catIcon`) | mixed 1 pt outlines, bars and discs, 12×11 |
| browser item types | device, plug-in, sample, clip, place | `live_browser_ui.zig:1019` | α60 box + top bar, waveform bars, box + triangle |
| history nodes | version graph | `history_ui.zig:391-486` | dots, rings, a floppy-like square |
| markers | locator, playhead, start / end, transient, warp | `live_ui.zig:522/631`, `view.zig:2887`, `arrsel_ui.zig:403`, `clip_view_ui.zig:1041-1084` | triangles, flags, stacked rects |

## Logos

- **App icon: none ships.** `scripts/bundle.sh:64-75` looks for `design/icon/3DAW.icns` or `design/icon/icon-1024.png`, and `design/icon/` does not exist (the app-package user test reports the icon as absent). No favicon in the web build.
- Wordmarks: web `index.html:51` (`<b>3DAW</b>` + dim "web"), Console ident tab "3daw" (`console_ui.zig:38`), the 3DAW Dot watermark in 3die (`view.zig:2895`), the window title.
- The tri-chevron mark of the 3die look (`die.zig:198`), kept by D73 for that look.
- Unshipped concepts: `design/concepts/R17-elements.html` (four logo ideas, a 7×7 pixel icon set).
