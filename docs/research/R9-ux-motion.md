# R9 — UX and motion research

Thread R9 · fills SPEC 5.9 and 12 · decisions D10, D12, D14, D23, D24 · 2026-12-05
Experiment: `design/tokens.json` v0.3.1 and `design/palette.html` (live demos).

> **Revised after D26–D36** (same day). D36 ("motion: almost none") overrides the animated parts of
> this report: every everyday UI change is now instant, and the earlier durations are kept only as
> **proposals P-M1…P-M7** (section 3a), not as tokens. Tokens were also aligned with D26 (flat
> panels, glass overlays), D27 (Blender-style areas), D28 (rainbow waveforms), D29 (editable themes,
> user-picked accent) and D35 (11 px Inter, UI zoom 75–200 %, per-area zoom). Where the text below
> disagrees with section 3a, 4b or the revised SPEC text, the later sections win.

All findings come from public material: vendor manuals and help pages, design-system
documentation, published HCI guidance and observed public behaviour. No binaries were inspected
(D2). No third-party art, icons or trade dress were copied (D6). Every number below is our own
choice, backed by the cited principle, not copied from another product.

---

## 1. Answer in 5 lines

1. Pro audio UIs win by **instant, pointer-bound feedback and density**, not by animation. Anything tied to audio time or to the pointer must never ease. Motion is only allowed when it shows where something went (fold, panel open, rack↔node morph).
2. Motion (D36): **everything is instant**. The research-backed durations (70 ms state changes, 90 ms view crossfade, 240 ms rack↔node morph, 80 ms cursor smoothing, and others) are filed as proposals P-M1…P-M7, each waiting on its own decision.
3. Density is a **window-wide switch** (Compact / Default / Comfortable) that scales rows and tracks only. Visible controls can be 16 px, but every pointer target gets a **24 px hit area** through padding (WCAG 2.5.8 spacing rule). Line-like objects get a 6 px grab zone.
4. **Focus, selection, peer selection and drop target are four visibly different states.** Focus = neutral ring outside. Own selection = amber fill and edge. Selection in an unfocused panel = dim fill. Peer selection = coloured outline only.
5. Presence follows Figma's model: cursors, name chips, selections and follow mode, sent at 30 Hz and never moving your view. Panels are flat and glass appears only on overlays (D26). Layout uses Blender-style areas (D27). Waveforms are rainbow by default with ramp presets (D28). Every colour is editable, and colours that depend on the accent are rebuilt from it (D29). For the sound-media future (D10), primitives are named by role, never by "audio".

---

## 2. Findings with sources

### 2.1 Response time and the "never ease what the user drives" rule
- Nielsen's limits: about 0.1 s for an action to feel like it causes the result directly, 1 s to keep the flow of thought, 10 s to hold attention. These are perception limits and have not changed since 1993. [NN/g response times](https://www.nngroup.com/alertbox/response-times.html), [NN/g video](https://www.nngroup.com/videos/3-response-time-limits-interaction-design/).
  → **Rule:** feedback lands in the frame the input is handled. Any animation follows that feedback and never replaces it.
- Blender's three interface principles: **non-overlapping, non-blocking, non-modal**. Blocking work must be clearly shown and cancellable. Blender avoids pop-ups that ask for data before an operation runs. [Blender HIG best practices](https://developer.blender.org/docs/features/interface/human_interface_guidelines/best_practices/), [Blender HIG](https://developer.blender.org/docs/features/interface/human_interface_guidelines/), [archived UI paradigms](https://wiki.blender.org/wiki/User:ThatAsherGuy/UI_Paradigms).
  → **Rules:** no animation blocks input, Escape restores prior state, editing happens in inspectors and not in modal dialogs.
- Apple HIG on motion: add motion with a purpose, not for its own sake. Too much motion distracts and can cause discomfort. Never use motion as the only way to carry information. With Reduce Motion on, reduce animation or replace it with a dissolve, highlight fade or colour shift. [Apple HIG Motion](https://developer.apple.com/design/human-interface-guidelines/motion), [Reduced-motion evaluation criteria](https://developer.apple.com/help/app-store-connect/manage-app-accessibility/reduced-motion-evaluation-criteria).
  → **Rule:** under Reduce Motion every duration becomes 0, except view crossfades, which stay opacity-only.

### 2.2 Durations and easing
- Material 3 motion separates *standard* easing (functional, short) from *emphasized* easing (expressive, longer). It provides a duration scale from about 50 ms to 1000 ms, where 150–250 ms is the "short/medium" band for component-level changes. The material.io docs say standard easing with short durations reads as direct and functional. [Material motion: duration & easing (M1 archive)](https://m1.material.io/motion/duration-easing.html), [Material Components Android motion docs](https://github.com/material-components/material-components-android/blob/master/docs/theming/Motion.md), [Material motion customization](https://material.io/design/motion/customization.html). The official m3.material.io token page did not load in search, so the curve values were checked against two independent mirrors. They agree on standard `(0.2,0,0,1)` and emphasized-decelerate `(0.05,0.7,0.1,1)`.
- Atlassian's motion guidance follows the same pattern: short, purposeful durations, with longer ones only for large spatial changes. [Atlassian: applying motion](https://atlassian.design/foundations/motion/applying-motion).
  → 3DAW sits at the **fast end** of these scales. A DAW user repeats the same action hundreds of times per session, so durations that feel "polished" in a consumer app become drag here. Hence micro 80→70 ms, base 180→160 ms, and a new rule: **a repeated action never exceeds `motion.duration.base`.**

### 2.3 Audio apps (public manuals and observed behaviour)
- **Ableton Live 12.** Tab switches between Session and Arrangement. Alt/Option+1/2 move focus to each view. Shift+Tab / F12 toggles Device and Clip view. Live 12 added a "Use Tab Key to Move Focus" option for keyboard navigation, which means **view switching and focus movement compete for the same key**. [Live 12 manual: Accessibility & keyboard navigation](https://www.ableton.com/en/live-manual/12/accessibility-and-keyboard-navigation/), [Live 12 keyboard shortcuts](https://www.ableton.com/en/live-manual/12/live-keyboard-shortcuts/), [New shortcuts in Live 12](https://help.ableton.com/hc/en-us/articles/12840878679452).
  Observed public behaviour: view switches are effectively instant, panels open without slide animation, and track height changes by Alt/Option+scroll on selected tracks ([forum](https://forum.ableton.com/viewtopic.php?p=1705301)).
  → 3DAW keeps the instant feel but adds a 90 ms opacity crossfade so the eye registers the change (it never slides). We also **keep Tab for view switching and Ctrl/Opt+Tab-style focus movement separate from day one**, so the setting conflict never arises. R1 owns the exact keymap.
- **Bitwig Studio.** Modulation is shown in place on the target control. Ranges are shown while mapping (units for linear parameters, ×/÷ for logarithmic ones). Mappings can be edited from the device or from the Inspector panel. [Bitwig: Unified Modulation System](https://bitwig.com/userguide/latest/the_unified_modulation_system), [Bitwig: Modulator](https://www.bitwig.com/userguide/latest/modulator).
  → **Rule for D12:** modulation and wiring are visible on the control itself in rack view. The node view is a second view of the same objects and does not hide information. Colour `modulation` is reserved for wires and modulation rings.
- **REAPER.** Layouts are fully user-definable (WALTER). Track panels adapt to their own height and width, and controls are hidden as the panel shrinks so the name label stays readable. Compact layouts trade controls for more visible tracks. [WALTER reference](https://www.reaper.fm/sdk/walter/walter), [SOS: customising REAPER's appearance](https://www.soundonsound.com/techniques/customising-reapers-appearance), [SOS: WALTER customisation](https://www.soundonsound.com/techniques/walter-customisation-reaper).
  → **Rule:** track headers degrade by priority as height shrinks (name → arm/mute/solo → meter → device/sub-label). Density modes change sizes and never type size.
- **FL Studio** (Channel Rack + Patcher) and **Logic Pro** (Track Stacks, single window with toggled panes): both show the same "one model, two views" idea. A linear stack and a graph or patcher present the same routing. Logic keeps its main editors docked in one window and toggles them, rather than using floating windows. (Public product documentation. These observations are general and were not measured.)
  → Supports D12's single data model, and keeping detail views docked (non-overlapping, as in Blender).

### 2.4 Best-in-class non-audio tools
- **Figma multiplayer.** Live cursors with name, follow-a-person, "spotlight" (ask others to follow you). Follow mode breaks on your own input. Cursor display is capped (200), with editors and followed users first. Users complain about forced observation and about zooming breaking follow. [Figma blog: multiplayer editing](https://www.figma.com/blog/multiplayer-editing-in-figma/), [How Figma's multiplayer works](https://madebyevan.com/figma/how-figmas-multiplayer-technology-works/), [Figma help: cursors limit](https://help.figma.com/hc/en-us/articles/1500006775761), [Figma help: spotlight/follow](https://help.figma.com/hc/en-us/articles/360040322673), [forum: disable observe mode](https://forum.figma.com/suggest-a-feature-11/disable-observe-mode-18772/index4.html).
  An open implementation of the same pattern interpolates remote cursors with a default lag of about 260 ms and expires presence after 45 s of no heartbeat. [Convex multiplayer cursors](https://www.convex.dev/components/convex-multiplayer-cursors).
  → 3DAW uses **80 ms** smoothing, not about 260 ms. In a DAW a peer's cursor often points at a time position ("here, bar 17"), so lag reads as wrong position. At 30 Hz updates (33 ms) we interpolate over about 2.5 packets: smooth, but close to real time. Presence never moves your view. Following ends on any input of your own, and zoom is kept local while following (a fix for the Figma complaint).
- **Linear.** The 2024 redesign raised navigation density and hierarchy while reducing visual noise: dimmer sidebars so the main content leads, fewer icons, contrast spent on content. [Linear: How we redesigned the Linear UI](https://linear.app/blog/how-we-redesigned-the-linear-ui), [changelog 2024-03-20](https://linear.app/changelog/2024-03-20-new-linear-ui), [Behind the latest design refresh](https://linear.app/blog/behind-the-latest-design-refresh).
  → **Rule:** chrome (browser, headers) stays at `surface.panel`/`raised` and dimmer text. Saturated colour is spent only on content (clips) and state (play, record, automation, modulation, presence).
- **Blender.** Non-modal editing, editors that can switch type in place, and one consistent interaction grammar (hover-to-target, G/R/S-style operations cancelled with Esc/right-click). See 2.1.
  → Supports "Escape restores exact prior state" and editor-type switching in place, which feeds the D10 streamlining in 2.6.

### 2.5 Hit targets and accessibility
- WCAG 2.2 SC 2.5.8 requires pointer targets of at least 24×24 CSS px, **or** enough spacing that a 24 px circle centred on each small target does not overlap another target. Padding can provide the size invisibly. [W3C Understanding 2.5.8](https://www.w3.org/WAI/WCAG22/Understanding/target-size-minimum.html), [Smashing: minimum target size](https://smashingmagazine.com/2024/07/getting-bottom-minimum-wcag-conformant-interactive-element-size/), [axe target-size rule](https://dequeuniversity.com/rules/axe/4.8/target-size).
  → **Tokens:** `size.hit.min` 16 (visible size), new `size.hit.target` 24 (hit area). Where neighbours are closer than 24 px (mixer button rows), hit areas split the gap evenly and never overlap. `size.hit.edge` 6 for line-like targets (clip edges, breakpoints, dividers). The cursor changes shape inside that zone, so users learn where it is.
- Non-text contrast: focus and selection indicators need at least 3:1 against adjacent colours (WCAG 1.4.11). The light-theme `accent` #c46f00 measured **2.05:1** on `surface.raised`, which fails. It is changed to #9a5500 (3.14:1 on raised, 4.71:1 on inset). Measured with the WCAG luminance formula (script in the experiment notes).

### 2.6 Streamlining toward a general sound-media tool (D10)
From Blender (editor types in place), Figma (one canvas, many object kinds) and REAPER (layouts as data):
- Name UI primitives **by role**: *lane, region/clip, envelope, marker, device, rack*. Do not name them by medium ("audio clip", "MIDI track"). Tokens already follow this (`track.height.*`, `automation`, `modulation`). Keep it that way, and add no `audio.*` tokens.
- Every view is an **editor type** that can be swapped in a docked area (arrangement, session, piano roll, spectral, node graph, later video or score lanes) without a new window.
- Density, motion and presence tokens are medium-agnostic. A future video or podcast lane reuses `track.height.*`, `hit.edge`, `snap.radius` and `presence.*` unchanged.
- Ableton-like layout and colour remain the baseline (D10). R9 does not propose any departure from D10. The above is only how to stay ready for it.

---

## 3. Options compared + recommendation

| Topic | Option A | Option B | Option C | Pick |
|---|---|---|---|---|
| View switch (Session↔Arrangement, Device↔Clip) | Instant (0 ms) | 90 ms opacity crossfade | 200 ms slide | **B**: as fast as A, but the eye catches the change. Slide implies spatial order that doesn't exist and costs time on a 100×/day action |
| Rack↔node morph (D12) | Hard cut | Crossfade between views | **Same boxes move to new positions** (240 ms, emphasized, stagger ≤ 60 ms, wires fade in after) | **C**: the only option that proves "one model, two views". The user sees which box became which node |
| Density | Fixed density | UI zoom (scale everything) | **Density modes** scaling rows/tracks only, plus OS-level UI zoom separately | **C**: Linear/REAPER-style. Scaling type with density hurts legibility |
| Hit targets | Visible = hit (16 px) | All visible controls 24 px | **16 px visible, 24 px padded hit area** | **C**: keeps Ableton density and meets WCAG 2.5.8 via spacing |
| Focus vs selection | One accent for both (v0.1) | **Separate**: neutral focus ring + amber selection + dim inactive selection | | **B**: keyboard navigation (Live 12 added it) needs focus visible without implying selection |
| Remote cursor smoothing | None (jumps at 30 Hz) | 80 ms linear | ~260 ms eased (common web default) | **B**: in a DAW the cursor is a time pointer, so lag misleads |
| Presence colours | 3 colours | **8 colours**, at least 22 ΔE from semantic colours, outline-only use | | **B**: 8 covers a band. Beyond 8, name chips disambiguate |
| Overshoot/spring | Springy settle | **No overshoot** | | **B**: a value or position that wobbles looks like a wrong value |

### 3a. Animation proposals after D36 (not tokens; each needs its own decision)

D36 sets every everyday UI duration to 0. The motion rows in the table above are therefore **superseded**. What is left of them is listed here so Jorik can adopt individual items later as numbered decisions. They are also stored as `motion.proposed` in `tokens.json`, so the palette can show them, but the app must not read them.

| ID | What | Proposal | Why it might earn a decision |
|---|---|---|---|
| P-M1 | Rack ↔ node view (D12) | Same boxes travel to their graph positions: 240 ms, cubic-bezier(0.05,0.7,0.1,1), stagger 12 ms (cap 60), wires appear after | The only way to see which box became which node. Preview it with the checkbox in the palette |
| P-M2 | Remote cursor smoothing (D14) | Linear interpolation over 80 ms between 30 Hz updates | Without it, peer cursors visibly step every 33 ms |
| P-M3 | View switch | 90 ms opacity crossfade for Session/Arrangement and Device/Clip | Helps the eye register the change. Close to instant |
| P-M4 | Area split/join, panel open | Neighbours reflow over 120 ms | Shows where the space came from |
| P-M5 | Drop settle | Dropped clip slides from the release point to its snapped slot over 120 ms | Confirms where it snapped |
| P-M6 | Overlay appear | ⌘K and menus fade in over 80 ms and close instantly | Softens glass appearing over busy content |
| P-M7 | Hover, press, toggle | 70 ms colour/opacity change | Softer state changes. The smallest of all the proposals |

Conditions for any adopted proposal: it never blocks input, has no overshoot, and Reduce Motion sets it to 0.
Things that are **not** animation, so D36 does not remove them: tooltip delay, presence label linger, edit flash and idle dim. These are timed states that switch on and off instantly.

---

## 4. Experiment

**Built:** `design/tokens.json` v0.2.0 and an extended `design/palette.html`. The palette loads the token file at runtime (D23) and now demos:
- a **density switch** (Compact / Default / Comfortable) that re-lays out the arrangement preview from `density.modes`
- **focus vs selection vs inactive selection vs peer selection vs drop target** side by side, with a focus ring on a track header and a peer's outline selection on a clip in the preview
- **presence**: 8 remote cursors updating at `presence.cursor.rate`, smoothed linearly over `presence.cursor.smooth`, name-chip ink picked by contrast, and an off-screen peer edge chip in the preview
- the **rack↔node morph**: five device boxes move between rack and graph positions using `motion.duration.morph`, `motion.easing.emphasized` and `motion.stagger`, then wires fade in with `fast`/`enter`. Clicking mid-flight reverses from the current position (CSS transitions retarget), so input is not blocked.
- tables for `interaction.*` and `presence.*`, and the motion, interaction and presence rule lists.

**Run:**
```bash
cd design && python3 -m http.server 8765
```
Then open <http://localhost:8765/palette.html>.

**Measured result (2026-12-05, in-app Chromium):**
- `tokens.json` parses. The page loads with **0 console errors** in both themes.
- 29 colour tokens per theme render. 11 interaction rows, 6 presence rows and 8 animated cursors render. Density modes re-layout the preview. The morph runs both ways.
- Contrast checks (WCAG relative luminance; ΔE76 in CIELAB), all scripted:
  - presence colours vs semantic colours (accent, automation, modulation, play, record, warn): min ΔE **26.9** dark / **22.5** light
  - presence vs presence: min ΔE 16.2 / 17.5 (they always carry a name chip)
  - presence vs `surface.inset`: ≥ **6.0:1** dark, ≥ **3.1:1** light (non-text 3:1 met)
  - `focus.ring` ≥ 13:1 dark, ≥ 9.9:1 light on raised surfaces
  - light `accent`: 2.05:1 (old) → **3.14:1** (new) on `surface.raised`
- Fixed a pre-existing palette bug: the page had no `<meta charset>`, so `·` rendered as `Â·` when served by `python3 -m http.server`.

Not measured: real frame timing of these motions in the Zig/WebGPU app. That belongs to R4/R8. Recommended MCP test: inject a drag and assert first visual change ≤ 1 frame, and assert a view switch finishes ≤ `motion.duration.view` + 1 frame.

### Token changelog (v0.1.0 → v0.2.0)

| Token | Old | New | Why |
|---|---|---|---|
| `$meta.version` / `status` / `units` | 0.1.0 | 0.2.0, R9 status, `units` added | Versioned R9 pass. Units stated once for the app loader |
| `themes.light.color.accent` | #c46f00 | **#9a5500** | 2.05:1 on `surface.raised` failed WCAG 1.4.11 3:1. Now 3.14–4.71:1 |
| `color.accent` (both) `use` | "Focus, selection outline, active toggle" | "Selection outline and active toggle in the focused panel" | Focus split out (below) |
| `color.focus.ring` (new) | — | dark #ffffff / light #151618 | Keyboard focus distinct from selection. Neutral, so it can't be confused with any presence colour |
| `color.selection.inactive` (new) | — | dark #36322b / light #e0d8cc | Selection in an unfocused panel stays visible but dim, so focus location is obvious |
| `color.drop.target` (new) | — | dark #f2a33a33 / light #9a550029 | Valid-drop fill during drag (8-digit hex) |
| `color.presence.3` | #5fe0b0 / #16a37a | **#b58cff / #8a4fe0** | Old mint was ΔE 27.5 from `state.play`. On a session grid a mint cursor reads as "playing" |
| `color.presence.4…8` (new) | — | 5 colours per theme | 8 collaborators, each at least 22 ΔE from semantic colours, at least 3:1 on inset |
| `color.presence.*` `use` | "cursor" | cursor, name chip, selection outline | Defines where presence colour may appear (outline-only) |
| `type.size.xs` `use` | parameter labels | + presence name chips | Chip size defined |
| `type.numeric` (new) | — | tabular-nums | Numbers don't jitter while dragging values |
| `size.row.height` (new) | — | 20 | List/browser rows, density-scaled |
| `size.hit.min` `use` | "Smallest clickable target" | Smallest **visible** control, hit padded to `hit.target` | Separates visual from hit size |
| `size.hit.target` (new) | — | 24 | WCAG 2.5.8 |
| `size.hit.edge` (new) | — | 6 | Grab zone for lines: clip edges, fades, breakpoints, dividers |
| `size.focus.ring.width` / `.offset` (new) | — | 2 / 1 | Focus ring geometry |
| `size.presence.outline` (new) | — | 1.5 | Peer selection outline stroke |
| `density` (new group) | — | compact / default / comfortable | Window-wide density switch. Default values = existing size tokens, so nothing moves by default |
| `interaction` (new group) | — | drag threshold 4 px (pen 8), fine 0.1×, knob throw 200 px, snap 6 px, autoscroll 24 px / 1200 px/s, tooltip 600 ms + 1500 ms warm, submenu 150 ms, hover 0 ms, 8 rules | Interaction physics were not specified anywhere before. App, MCP tests and palette now share them |
| `presence` (new group) | — | 30 Hz, 80 ms smoothing, label linger 2.5 s, idle fade 30 s, 16 cursors max, edit flash 400 ms, 7 rules | D14 presence behaviour as data |
| `motion.duration.micro` | 80 | **70** | Repeated hover/press. Fast end of Material's short band |
| `motion.duration.view` (new) | — | **90** | Keyboard view switch, opacity only |
| `motion.duration.base` | 180 | **160** | Panels toggle many times per session. Keeps 50 repeats under 10 s total |
| `motion.duration.morph` (new) | — | **240** | Rack↔node (D12) gets its own token. It was on `slow` before |
| `motion.duration.slow` | 280, used for morph | **320**, rare one-shots only | Morph moved out. `slow` is never used for a repeated action |
| `motion.duration.instant` `use` | audio-bound | + scroll, zoom, drag-follow | Pointer-bound motion also never eases |
| `motion.stagger` (new) | — | 12 ms step, 60 ms cap | Group moves read as a sequence without adding latency |
| `motion.easing.emphasized` (new) | — | cubic-bezier(0.05, 0.7, 0.1, 1) | Morph and drop-settle: fast departure, soft landing |
| `motion.easing.linear` `use` | time-bound | + remote cursor interpolation | |
| `motion.rules` | 4 rules | 9 rules | Pointer 1:1, view crossfade only, purpose-only motion, no overshoot, repeat-action cap, Reduce Motion keeps opacity crossfade |

### 4b. Token changelog v0.2.0 → v0.3.0 (alignment with D26–D36)

| Token | Old (v0.2.0) | New (v0.3.0) | Why |
|---|---|---|---|
| `motion.duration.*` | micro 70, fast 120, view 90, base 160, morph 240, slow 320 | **only `instant: 0`** | D36: everyday UI is instant |
| `motion.stagger` | 12 / 60 ms | removed (in P-M1) | D36 |
| `motion.easing.*` | standard, enter, exit, emphasized, linear | only `linear` (audio-time drawing) | D36. The curves are kept in the proposal text |
| `motion.policy` (new) | — | D36 statement | Readers see the rule before the tokens |
| `motion.rules` | 9 rules | 6 rules | Instant everywhere. Timed states never fade. Conditions for any future animation |
| `motion.proposed` (new) | — | P-M1…P-M7 | Proposals as data for the palette. The app ignores them |
| `presence.cursor.smooth` | 80 ms | **0** | D36. 80 ms is now P-M2 |
| `presence.idle.fade` / `edit.flash` `use` | fade / flash | instant dim / on-off outline | Not animation. D36-compatible |
| `color.area.header`, `.area.header.active`, `.area.split.guide`, `.area.join.shade`, `.workspace.tab`, `.workspace.tab.active` (new, both themes) | — | see file | D27 areas: header strip, active area, split/join previews, workspace tabs |
| `color.overlay.glass`, `.overlay.border`, `.overlay.shadow` (new) | — | dark #26272ab8 / #ffffff1a / #00000080; light #f0f0f1c7 / #0000001f / #00000040 | D26: glass only on overlays. Translucent fill over OS vibrancy/blur |
| `color.waveform.body` (new) | — | dark #18191b, light #2b2c30 | D28: rainbow waveforms need a dark ground, so the clip colour moves to the title strip. In the light theme the body also stays dark (see open question 7) |
| `color.accent` `use` | — | "user-pickable (D29); derived tokens follow it" | D29 |
| `themeRules` (new group) | — | `derive`: accent.soft = accent 24 % into inset, selection.inactive = 10 %, drop.target = accent at 20 % alpha, area.split.guide = accent. `checks`: contrast and ΔE rules | D29: when a user, theme file or mod changes the accent, dependent colours are rebuilt. Shipped values stay hand-tuned |
| `$meta.editable` (new) | — | statement | D29: colour keys are stable API, values are user-editable (also over MCP) |
| `waveform` (new group) | — | default `spectrum`; presets spectrum, heat, ice, clipTint, solid; log-Hz stops; custom ramps 2–8 stops; alpha 0.9 | D28. Slices are coloured by spectral centroid through the ramp. `"clip"` stops tint from the clip colour |
| `type.default` (new), `type.size.sm` `use` | — | `sm` = 11 px Inter is the base | D35 |
| `scale` (new group) | — | `ui.zoom` 75–200 % (steps 75…200, default 100), `area.zoom` 75–200 % multiplied with it, pixel-snapping rule | D35 global + per-area zoom (D27) |
| `area` (new group) | — | header 22, border 1, corner hotspot 10, min 120×48, workspace tab 24, 7 rules | D27 split/join, editor per area, workspaces. Flat with no gaps (D26) |
| `overlay` (new group) | — | blur 24 px, saturate 1.4, radius 8, shadow 0 12px 32px, ⌘K width 640 / row 28, drawer 320, 4 rules | D26, D32. Glass only here. Reduce Transparency → opaque |
| `interaction.palette.debounce` (new) | — | 0 ms | D32/D33: ⌘K updates on every keystroke. Sound-library results stream in below local results |
| `density` | kept | kept | Not covered by D35. Density changes rows only, while zoom scales everything (see open question 8) |

Palette v0.3.0 changes:
- Rainbow waveforms in the preview, with a preset selector and ramp strips.
- UI-zoom selector.
- Accent picker that rebuilds derived tokens live and warns below 3:1.
- Glass ⌘K overlay: ⌘K / Ctrl+K or the button opens it, Esc or click-away closes it, and it falls back to opaque under Reduce Transparency.
- Areas & workspaces demo with split guide, join shade and corner hotspots.
- Overlay token table, motion policy and proposals table.
- The rack↔node switch is instant, with an opt-in P-M1 preview.
- The motion "Play" demos are removed.

Verified in the in-app browser: 0 console errors in dark and light; ⌘K, zoom 125 %, the Heat preset and an accent change to #3fa7ff (accent.soft rebuilt to #203a50) all work.

Earlier palette changes (v0.2.0): `<meta charset>`, the light-theme page accent follows the token, a density switch, focus/selection/drop panel, interaction tables, presence demo, morph demo, contrast-picked name-chip ink. The JSON shape the page already read is unchanged (all v0.1 paths still exist), so older readers keep working.

---

### 4c. Token changelog v0.3.0 → v0.3.1 (D44, A10)

| Token | Old (v0.3.0) | New (v0.3.1) | Why |
|---|---|---|---|
| `motion.duration.micro/fast/view/base/settle/morph/cursor` | absent (only `instant`) | present, **all 0**, each `use` names its proposal | A10: code can reference the named durations now and stays instant. Adopting a proposal later changes only a value |
| `motion.proposed` (new; replaces `motion.proposals`) | list only | `active: false`, proposed `duration` values (70/80/90/120/120/240/80 ms with IDs), `stagger`, the four `easing` curves, `list` P-M1…P-M7 | A10: proposals are kept apart from active tokens. The palette shows them as inactive, and its P-M1 preview reads from here |
| P-M7 (new proposal) | — | 70 ms hover/press/toggle | The former `micro` value, so every v0.2 duration has a proposal ID |
| `presence.cursor.smooth` `use` | — | points to `motion.duration.cursor` (0) and P-M2 | One source for the value |
| `$meta.provenance` (new) | — | statement | D44/D6: every value was chosen by hand or computed here. None was sampled from Live. Type is Inter/JetBrains Mono (OFL), and icons and shapes are drawn by us. The palette shows this under "Colour" |

D44 check of the existing set:
- **Feel:** flat, dense, grey surfaces with 1 px dividers, as D44 asks. Topology comes from R1 and workflows from Live.
- **Colours:** our own hex values. The surface greys are a neutral ramp, not picked from Live. Clip colours, presence colours and waveform ramps were all chosen or computed here.
- **Accent risk:** the dark-theme accent (#f2a33a, amber) is in the same broad hue family as Live's default highlight colours. A colour family is not trade dress, and the accent is user-pickable (D29), but if Jorik wants more distance a cooler default is a one-token change. Raised as open question 10.
- **Type:** Inter + JetBrains Mono, not Live's typeface.
- **Shapes:** `radius` 0/2/4, our own knob and icon drawing (A4 describes control behaviour, not artwork).

---

## 5. Proposed SPEC text

### 5.9 Animations & transitions  (← R9; D36 governs; D12, D14, D24)

**Behaviour**
- **D36: motion is almost none.** Every everyday UI change is instant (`motion.duration.instant` = 0). This covers hover, press, menus, overlays, panels, view switches (Session/Arrangement, Device/Clip), area split/join, the rack↔node view switch, track fold and lane add/remove.
- Audio-bound visuals (playhead, meters, waveforms drawn while recording, follow-scroll) are drawn at their true position every frame. That is rendering, not animation.
- Pointer-bound visuals (drag, scroll, zoom, scrub, value drags) track the pointer 1:1.
- Every input gets visible feedback in the frame it is handled.
- Timed states are not animation, and they switch on and off instantly:
  - tooltip delay (`interaction.tooltip.delay`)
  - presence name-chip linger
  - peer edit outline (`presence.edit.flash`)
  - idle dim
- Adding any animation requires its own numbered decision. Candidates are P-M1…P-M7 (R9 report, section 3a). An adopted animation must never block input, has no overshoot, and Reduce Motion sets it to 0.
- **Rack↔node view (D12):** an instant switch. Each device and chain box keeps its identity and its stored node position, so the user can find it by name and colour. P-M1 is the proposed animated version.
- **Presence (D14):** remote cursors jump to each 30 Hz update (P-M2 proposes 80 ms smoothing). Presence never scrolls, zooms or switches your view.

**Data model.** Node-view positions are project data (CRDT, R6/R7). Reduce Motion is a per-user preference and matters only once an animation decision exists.

**UI.** Reads `motion.*`, `interaction.*`, `presence.*` from `design/tokens.json`. The app ignores `motion.proposed`.

**MCP (D13).** Because nothing animates, a UI-tree snapshot taken right after an action is already final. `ui.wait_idle` exists for future animation decisions and returns at once today.

**Tests.**
1. Input→first-pixel latency ≤ 1 frame for click, drag start and key.
2. View switch, area split/join and rack↔node switch complete within 1 frame.
3. A token-lint fails the build if any `motion.duration` other than `instant` is non-zero without a decision ID in its `use`.
4. A rack↔node round-trip leaves identical rack state (golden UI tree).

**Experiment.** `design/palette.html`: "Rack ↔ node view" (instant, with opt-in P-M1 preview), "Presence", "Motion" (policy, proposals).

**Open.** Which of P-M1…P-M7, if any, Jorik wants as decisions.

### 12. Design system  (← R9; D6, D9, D10, D23, D26–D29, D35, D36)

**Source of truth.** `design/tokens.json` (semver). The app loads it at start and hot-reloads it in dev. `design/palette.html` renders it live. Token **keys** are stable API for themes and mods. **Values** are user-editable live (D29), through theme files, the settings UI and MCP. Every token change in the repo carries a changelog line with its reason.

**Token groups.**
- `themes.<name>.color.*` (Studio Dark, Studio Light): role-named colours.
  - `surface.*`, `line.*`, `text.*`
  - `accent`, `accent.soft`, `selection.inactive`, `focus.ring`, `drop.target`
  - `area.*`, `workspace.*`, `overlay.*`
  - `waveform.body`, `automation`, `modulation`, `state.*`, `presence.1–8`
  - Never medium-named (D10 sound-media future).
- `themeRules`: `derive` rebuilds accent-dependent colours when the accent is changed (D29). `checks` lists the contrast and ΔE rules, run on every theme edit as warnings.
- `clipColors` (16), `waveform` (D28: default `spectrum`; presets spectrum, heat, ice, clipTint, solid; custom 2–8-stop log-Hz ramps; `"clip"` stops tint from the clip colour), `meter`.
- `type`: Inter / JetBrains Mono, base `sm` = 11 px (D35), tabular numbers.
- `scale` (D35): `ui.zoom` 75–200 % globally and `area.zoom` 75–200 % per area, multiplied together and snapped so 1 px lines stay crisp. Content zoom (time, pitch) is separate.
- `space`, `radius`, `size`: `hit.min` 16 visible, `hit.target` 24 hit area, `hit.edge` 6, focus ring, presence outline.
- `area` (D27): header 22, 1 px borders, no gaps, 10 px corner hotspots, min 120×48, workspace tabs 24.
- `overlay` (D26): glass parameters and ⌘K / drawer sizes.
- `density`: compact/default/comfortable row and track sizes.
- `interaction`, `presence`, `motion` (D36/A10: every `duration` is 0; inactive `proposed` block holds R9 values).

**Rules.**
1. **Flat where you work (D26):** panels and areas are opaque, separated by 1 px `line.divider`, with no shadows, gradients or blur. Glass (`overlay.glass` + blur/vibrancy, `overlay.border`, `overlay.shadow`, `overlay.radius`) appears only on overlays: ⌘K palette, menus, context menus, browser drawer, tooltips. With OS Reduce Transparency on, overlays become opaque `surface.panel`. Overlays are non-modal: no scrim, and Esc or click-away closes them.
2. **Areas (D27):**
   - Any area can be split from a corner hotspot (guide in `area.split.guide`) or joined across a border (the area being removed is shaded with `area.join.shade`).
   - Each area has a header with an editor-type picker. Any editor can go in any area.
   - Dragging a divider resizes neighbours 1:1. Double-click a divider to equalise.
   - Ctrl/Cmd+Space maximises the area under the pointer.
   - Workspace tabs hold whole layouts. The default workspace reproduces Live's layout (D10).
   - Layouts are per-user unless saved into the project.
3. **Waveforms (D28):** audio clips draw frequency-coloured waveforms by default. Each slice is coloured by its spectral centroid through the active ramp on a log-Hz scale, over `waveform.body`. The clip colour stays in the title strip. Users choose a preset, a custom ramp or solid clip colour, per project or per clip. The engine supplies a per-slice centroid with the waveform overview data (R3/R4).
4. **Editable colour (D29):** every colour token can be edited live. Changing `accent` rebuilds the `themeRules.derive` colours. Edits that break `themeRules.checks` show a warning and are never blocked.
5. **Type & zoom (D35):** 11 px Inter base. Type never shrinks with density. UI zoom and area zoom scale every size token, including hit areas.
6. **Density:** Ableton-baseline density is the default. Chrome stays desaturated, and colour is spent on content and state. Track headers hide controls by priority as height shrinks.
7. **Hit targets:** visible ≥ `hit.min`, hit area ≥ `hit.target` via padding (split evenly between close neighbours), `hit.edge` for lines.
8. **Four distinct states:** keyboard focus (`focus.ring`, outside), own selection (`accent.soft` + `accent` edge), selection in an unfocused panel (`selection.inactive`), peer selection (presence colour outline only).
9. **Contrast:** text ≥ 4.5:1. Indicators ≥ 3:1. Presence colours ≥ 20 ΔE76 from semantic colours.
10. **Motion (D36):** see 5.9. Instant unless a decision says otherwise.
11. **Originality (D6):** no third-party icons, art or trade dress. Ableton parity is at the level of panel function, drawn with our own tokens.

**MCP.**
- `design.get_tokens` returns resolved tokens for the active theme, zoom and density.
- `design.set_token {key, value}` makes a live edit (D29), runs the checks and returns warnings.
- The UI tree reports node state (`focused`, `selected`, `selected_inactive`, `peer_selected_by`, `area_id`, `editor_type`).

**Tests.**
- Token schema validation, plus the D36 lint (no non-zero durations without a decision).
- Contrast/ΔE script over both themes and after a random accent pick.
- Palette loads with 0 console errors.
- Golden screenshots of the palette for both themes × 3 densities × zoom 75/100/200 %.

## 6. Open questions / new decisions needed

1. **Keymap split (for R1):** should Tab stay "switch Session/Arrangement" permanently, with focus movement on Ctrl+Tab / F6-style keys? R9 recommends yes, so Live 12's either/or setting never arises. Not a contradiction of any decision. It needs R1 to confirm against the full keymap.
2. **Presence colour assignment:** is the colour per peer per project (stable across sessions) or per session join order? R9 recommends stable per user identity (hash to 1–8, re-pick on collision). Needs R6's identity model.
3. **Morph layout persistence:** are node-view positions stored in the project (shared with peers) or per user? R9 recommends in the project, so a co-editor sees the same graph. R6/R7 to confirm the CRDT cost.
4. ~~Reduce Motion exception~~. Resolved by D36: everything is instant.
5. ~~Light theme accent~~ #9a5500: **accepted** (2026-12-05). Original note: shifted darker for contrast. This is a visible brand change on the light theme. Flagged rather than silently accepted; revert if unwanted, but the 3:1 rule then fails.
6. Not measured here: real frame timings in the Zig/WebGPU window (R4), the MCP timing tests (R8), and the cost of computing per-slice spectral centroids for waveform overviews (R3/R4).
7. **Light-theme waveform body:** rainbow waveforms need a dark ground, so `waveform.body` stays dark (#2b2c30) in Studio Light. The alternative is darker ramp variants on a light body. R9 recommends the dark body, because the ramps then stay identical across themes.
8. **Density vs UI zoom:** D35 gives zoom (which scales everything). R9's density modes change only row and track heights. Keep both, or drop density and rely on zoom plus per-track height? R9 leans toward keeping both: they solve different problems ("more tracks" vs "bigger UI").
9. **P-M1…P-M7:** which animations, if any, should become decisions? P-M1 (rack↔node morph) and P-M2 (cursor smoothing) have the strongest case.
10. **Default accent hue (D44):** keep amber #f2a33a / #9a5500, or move to a cooler default to put more distance from Live's look? Either way it stays user-pickable (D29). R9 recommends keeping amber unless Jorik wants more distance. It reads well on grey and does not collide with the presence, modulation or automation colours.
