# R1 — Ableton Live 12 behaviour & layout study (clean-room)

Thread R1 · fills SPEC §5 (with R9 for §5.9) · status: **report v1, 2026-12-05**
Method: public sources only (Live 12 manual, Ableton release notes, reviews, forums, other DAWs' manuals)
plus observation of the running app's UI. No binaries were opened, decompiled or inspected (D2). D25 (2026-12-05)
also allows black-box study: rendering audio through Live and screen-recording its UI. Those tests are specified and
the analysis tool is built (§4). Part of them **ran through LiveBridge on 2026-12-05** (§4.1); the rest needs Live ≥ 12.3.
Nothing here copies Ableton art or trademarks; the layout map is our own schematic (D6).
Source quality: Live 12 manual chapters, Bitwig guide pages and the FL piano-roll page were read directly. Logic, REAPER,
release-notes and review links come from search results (titles/snippets), not full reads; facts drawn from them
(REAPER segment shapes and automation items, Logic time handles, the Live 12 Transform/Generate list) should be
re-checked before they become binding SPEC text.

---

## 1. Answer in 5 lines

1. Live's layout is one window with a fixed panel topology: Control Bar on top, Browser left, **main view** (Session *or* Arrangement, Tab toggles) centre, **Detail view** (Clip and/or Device, stackable in Live 12) bottom, Info/Status strip at the very bottom. Every panel toggles with a key and resizes by dragging its divider.
2. Its behaviour model is simple and worth copying: one clip plays per track; Session launches override Arrangement until "Back to Arrangement"; everything is quantized to a global launch grid; editing happens in one shared Detail area.
3. Live has almost **no motion**: panels snap, views swap instantly, the only animation is tempo-synced blinking and playhead scroll. 3DAW should keep the topology but add short, interruptible transitions (D24, R9).
4. Live's weak spots are the ones D10 names: piano roll (no per-note expression outside MPE, no CC lanes with shapes, no ghost notes of other tracks, no chord tools beyond "add interval"), automation (no Read/Touch/Latch/Write/Trim modes, no automation clips/items, track-bound automation only) and envelopes (clip envelopes are a separate, confusing model; no modulators on lanes).
5. Recommendation: Live-shaped layout + Bitwig-style per-note expressions & operators, REAPER-style automation modes/items/segment shapes, FL-style chord/scale tools and ghost notes, Logic-style time handles — all on **one lane model** shared by automation, clip envelopes, modulation and shaper lanes (D17).

---

## 2. Findings with sources

Shortcuts are written Mac / Win. "Observed" = user observation of the running app or public videos; no measurements were possible from screenshots in this session (see §4).

### 2.1 Window topology and panel toggles

| Panel | Where | Toggle | Notes |
|---|---|---|---|
| Control Bar | top, full width | always shown | transport, tempo, quantization chooser, Follow, Draw mode, CPU/MIDI indicators ([concepts][concepts]) |
| Browser | left | ⌘⌥B or ⌘⌥5 / Ctrl+Alt+B | sidebar (Collections, Library, Places) + content list; resizable middle divider; can grow to full height (View menu); dragging its bottom edge down closes Info/Detail ([browser][browser], [keys][keys]) |
| Overview | under Control Bar, Arrangement only | ⌘⌥O | mini-map of the whole song; drag to scroll/zoom, double-click zooms out ([arr][arr]) |
| Main view | centre | Tab toggles Session ⇄ Arrangement | ⌥1 / ⌥2 focus Session / Arrangement ([keys][keys]) |
| Clip View | bottom | ⌘⌥3 | resize by dragging top border; drag to bottom closes; ⌘⌥E toggles full height ([clip][clip], [midi][midi]) |
| Device View | bottom | ⌘⌥4; double-click track title opens it | Live 12: Clip and Device views can be **stacked** with the triangle toggles bottom-right ([instr][instr], [concepts][concepts]) |
| Mixer sections | inside Session (under clip grid) and, since Live 12, an Arrangement mixer | ⌘⌥M; In/Out ⌘⌥I; Sends ⌘⌥S; Returns ⌘⌥R; View ▸ Mixer Controls | sections: I/O, Sends, Returns, Mixer, Track Delay, Crossfader, Performance Impact ([mix][mix]) |
| Groove Pool | browser area | ⌘⌥6 | ([keys][keys]) |
| Info View / Help | bottom-left | View menu | hover help for any control (observed) |
| Status bar | bottom strip | always | messages, track/clip selector toggles (observed) |
| Video window | floating | ⌘⌥V | ([keys][keys]) |

Swap Clip⇄Device: ⇧Tab or F12 ([keys][keys]). Focus shortcuts ⌥1–⌥5 move keyboard focus between Session, Arrangement, Clip, Device, Browser ([keys][keys]) — Live 12 made keyboard navigation of all panels a release theme ([relnotes][relnotes]).

### 2.2 Session view

- Grid of **tracks (columns) × scenes (rows)**; each cell is a clip slot with a launch triangle; Enter launches the selected slot, arrows move ([session][session]).
- Per-track **stop buttons**; Edit ▸ Add/Remove Stop Button (⌘E); Stop All Clips on the Main track ([session][session]).
- **Scenes** launch a row; the next scene auto-selects unless disabled; a scene can carry tempo (20–999 BPM) and time signature ([session][session]).
- Global **launch quantization** in the Control Bar; ⌘6 (1/16) … ⌘9 (1 bar), ⌘0 off ([keys][keys]).
- **Follow actions** are a Session-clip property (⇧↩ toggles; ⌘⇧↩ creates a chain) ([clip][clip], [keys][keys]).
- Capture/insert: ⌘I insert scene; ⌘⇧I captured scene; ⌘⇧M insert MIDI clip ([keys][keys]).
- Track width: drag title-bar edges; narrows down to launch buttons only; ⌥-drag resizes all ([session][session]).

### 2.3 Arrangement view

- Linear timeline; track headers with mixer controls sit **right** of the clips (Live convention); Overview strip on top; scrub area/locators above the lanes ([arr][arr]).
- One clip per track plays: a launched Session clip overrides the Arrangement clip on that track; **Back to Arrangement** (F10, button lights) restores it ([concepts][concepts], [keys][keys]).
- Arrangement Record (⇧F9) captures Session launches into the timeline ([session][session]).
- **Follow** switch: view scrolls with playhead; pauses while editing, resumes on stop/restart or click ([arr][arr]).
- Track height: drag split line, ⌥+/−, ⌥-drag resizes all, **H** optimises height, **W** width, **Z** zoom to selection, **X** back ([arr][arr], [keys][keys]).
- Zoom: +/−, ⌘-scroll; ⌥-scroll zooms a selected track vertically ([arr][arr]).
- Editing: ⌘E split, ⌘J consolidate, ⌘⇧J crop, ⌘⌥F fade, ⌘L loop selection, grid ⌘1/⌘2 narrow/widen, ⌘3 triplet, ⌘4 snap, ⌘5 fixed/adaptive ([keys][keys]).

### 2.4 Browser

- Sidebar: Collections (colour labels, keys 1–7), Library categories, Places (folders, packs, Splice in Live 12.1+) ([browser][browser]).
- Live 12: **tags** (factory, user, sub-tags, auto-tags from sound analysis of samples ≤ 60 s), Filter View (⌘⌥G), **Similar Sounds** search (⌘⇧F), search history ⌘[ / ⌘] ([browser][browser], [concepts][concepts]).
- Preview toggle; ⇧↩ previews; preview syncs to song tempo (observed).

### 2.5 Clip / Detail view

- Title bar: clip activator, name, colour ([clip][clip]).
- Left panels (Live 12): **Clip** (start/end, loop, signature, groove, **scale**), **Extended** (launch mode, follow actions, MIDI bank/program), **Audio** (warp, gain, pitch, RAM/HiQ) or **Pitch & Time** (MIDI), **Transform / Generate** (MIDI Tools). Panels fold by double-clicking title; layout auto/horizontal/vertical ([clip][clip]).
- Editor tabs: audio = Sample · Envelopes; MIDI = Notes · Envelopes · MPE. ⌥⇧1/2/3 switch tabs ([clip][clip], [keys][keys]).
- MIDI Transformations (Arpeggiate, Connect, Ornament, Quantize, Recombine, Span, Strum, Time Warp, Velocity Shaper …) and Generators (Rhythm, Seed, Shape, Stacks, Euclidean) arrived in Live 12 ([relnotes][relnotes], [mr-guide][mr-guide]).

### 2.6 Device chain

- Horizontal chain left→right in Device View: MIDI effects → instrument → audio effects; drag from browser to insert ([instr][instr]).
- Devices fold by double-clicking title; Racks hold parallel chains + 8/16 macros; chain list and macro section fold out left of the rack (manual "Instrument, Drum and Effect Racks" chapter; observed).
- Device View and Clip View stack vertically in Live 12, so notes and devices are visible together ([instr][instr]).

### 2.7 Mixer

- Per track: meter (peak + RMS, input when monitoring), volume, pan (stereo or **split stereo**), activator (mute), solo, arm; optional performance-impact meter, track delay (ms/samples), resizable meters with dB scale ([mix][mix]).
- Sends with pre/post on returns; crossfader with 7 curves and A/B assignment; Solo/Cue switch needs ≥ 4 outputs ([mix][mix]).
- Live 12 added the **mixer to Arrangement View** (⌘⌥M; ⌥⇧M focus) ([arr][arr], [keys][keys]).

### 2.8 Piano roll (MIDI note editor)

- Header: Fold (F), Fold to Scale (G), Highlight Scale (K), Find & Select Notes (8 filters: pitch, time, chance, condition, count, duration, scale, velocity) ([midi][midi]).
- Lanes below: Velocity, Release Velocity, **Chance**, velocity **deviation** (random range); ⌘↑/↓ ±10 ([midi][midi]).
- Draw mode (B); click on note erases; pitch-lock option; note stretch markers when several notes selected (also stretch linked clip envelopes) ([midi][midi]).
- Split (hold E), Chop ⌘E, Join ⌘J, Fit to time ⌘⌥J; Transpose, Fit to Scale, Invert, Humanize, Reverse, Legato, ×2 / ÷2 ([midi][midi]).
- **Multi-clip editing**: up to 8 clips (Session: looped clips; Arrangement: up to 8 tracks); Focus mode N; velocity/chance only edit the foreground clip ([midi][midi]).
- MPE tab edits per-note pitch-bend / slide / pressure curves, only for MPE-capable devices ([clip][clip]).

### 2.9 Automation & envelopes

- Automation Mode (**A**) shows lanes; chooser picks device + parameter; LEDs mark automated controls; lanes can be split out per parameter ([auto][auto]).
- Breakpoints: click a segment to add, double-click empty space to add, click a point to delete, right-click Edit Value; ⌥-drag a segment to **curve** it, ⌥-double-click resets ([auto][auto]).
- Draw mode draws **steps at grid width**; time-selection handles stretch/skew; Simplify Envelope; **Insert Shape** (sine, triangle, saw, inverse saw, square, ramps, ADSR) ([auto][auto]).
- Lock Envelopes pins automation to song time when clips move ([auto][auto]).
- Recording: Automation Arm + Arrangement Record. Mouse recording behaves touch-style, controllers latch until loop end; there are **no selectable automation modes** (no Read/Touch/Latch/Write/Trim) ([auto][auto], [kvr-modes][kvr-modes], [forum-wish][forum-wish]).
- Manual override disables automation; the Re-Enable Automation button lights ([auto][auto]).
- **Clip envelopes** are a second system: per-clip, modulate (relative) or automate device/mixer params, can be unlinked from the clip loop ([concepts][concepts]). Session automation only exists as clip envelopes ([forum-session][forum-session]).
- Tempo is automatable on the Main track ([auto][auto]).

### 2.10 Key commands — baseline set (functional, from [keys][keys])

| Area | Command | Mac / Win |
|---|---|---|
| Views | Session ⇄ Arrangement | Tab |
| | Clip ⇄ Device | ⇧Tab, F12 |
| | Browser / Clip / Device / Groove / Mixer | ⌘⌥B · ⌘⌥3 · ⌘⌥4 · ⌘⌥6 · ⌘⌥M |
| | Focus Session/Arr/Clip/Device/Browser | ⌥1…⌥5 |
| | Full screen | ⌃⌘F / F11 |
| Transport | Play/stop · continue · record · arr. record | Space · ⇧Space · F9 · ⇧F9 |
| | Back to Arrangement · metronome · to start | F10 · O · Home |
| Edit | cut/copy/paste/duplicate/undo/select all | ⌘X C V D Z A |
| | rename · delete | ⌘R · ⌫ |
| | split · consolidate · crop · fade · loop | ⌘E · ⌘J · ⌘⇧J · ⌘⌥F · ⌘L |
| Tracks | audio · MIDI · return · group | ⌘T · ⌘⇧T · ⌘⌥T · ⌘G |
| | arm · solo · deactivate · fold | C · S · 0 · U |
| Grid/zoom | narrow · widen · triplet · snap · fixed | ⌘1 ⌘2 ⌘3 ⌘4 ⌘5 |
| | zoom to sel · back · opt. height · opt. width | Z · X · H · W |
| Draw/auto | draw mode · automation mode | B · A |
| MIDI | fold · fold to scale · highlight scale · focus | F · G · K · N |
| | quantize · quantize settings | ⌘U · ⌘⇧U |
| Session | launch · insert scene · captured scene | ↩ · ⌘I · ⌘⇧I |
| Browser | search · similar · history | ⌘F · ⌘⇧F · ⌘[ ⌘] |

### 2.11 Panel sizes and states (estimates, to be measured)

Live scales its whole UI by the Zoom preference (50–200 %). Figures below are **estimates at 100 % zoom in logical points**, from public screenshots/videos and observation, accuracy ±20 %. They are placeholders until the measurement in §4 runs.

| Element | Default | Min / states |
|---|---|---|
| Control Bar height | ≈ 30 pt | fixed |
| Overview strip (Arr.) | ≈ 16 pt | hidden / shown |
| Browser width | ≈ 260 pt (sidebar ≈ 110 + list) | hidden / normal / full-height |
| Detail view height | ≈ 230 pt | hidden / normal / full-height (⌘⌥E) / Clip+Device stacked |
| Status bar | ≈ 20 pt | fixed |
| Info View width | ≈ browser width, bottom-left | hidden / shown |
| Session track width | ≈ 95 pt | ≈ 40 pt (launch buttons only) … ≈ 250 pt |
| Clip slot height | ≈ 18 pt | fixed per zoom |
| Arr. track height | ≈ 60 pt | folded ≈ 20 pt; unfolded drag; H = fit all |
| Arr. track header (right) | ≈ 210 pt | grows with Mixer controls |
| Device title bar | ≈ 18 pt | device folded = title strip only |
| Automation lane | ≈ 50 pt | per-lane drag |

### 2.12 Animation & transitions (observed)

| Event | Live 12 behaviour |
|---|---|
| Panel show/hide, view swap (Tab) | instant, 0 ms, no easing |
| Divider drag | follows pointer 1:1, no inertia |
| Clip/scene armed to launch | slot blinks in tempo until the quantize point (beat-synced, not time-based) |
| Playing clip | progress wedge / triangle in slot; playhead in Arrangement |
| Follow scrolling | page-jump or continuous (preference), no smoothing |
| Zoom | instant per step / continuous with scroll, no tween |
| Hover | instant highlight; Info View text swaps immediately |

Live has no motion tokens to inherit; R9 owns durations/easings, R1 only states where motion is allowed.

### 2.13 Where Live is weak — and who does it better

| Area | Live 12 gap | Better elsewhere |
|---|---|---|
| Per-note expression | Only via MPE tab, only for MPE devices | **Bitwig**: per-note velocity, chance, gain, pan, timbre, pressure, **micro-pitch** (±24 st) lanes for any instrument; expressions routable to any parameter ([bw-notes][bw-notes]) |
| Note logic | Chance + velocity range; conditions only via Find & Select | **Bitwig Operators**: chance, repeats (with velocity curve), occurrence (first/fill/previous), recurrence (per-loop pattern up to 8) ([bw-ops][bw-ops]) |
| Context | Multi-clip editing max 8, velocity only on foreground | **FL** ghost notes from other channels; **Bitwig** layered editing by track/channel ([fl-pr][fl-pr], [bw-notes][bw-notes]) |
| Harmony | Add interval; Live 12 Stacks/Strum transforms | **FL** chord stamp & chord progression, scale snap on entry + scale shading; **Logic** Scale Quantize + chord track ([fl-pr][fl-pr], [logic-sq][logic-sq]) |
| Drawing | Draw mode adds/erases | **FL** paint, slice, stretch tools; **Logic** brush tool; **Bitwig** quick-draw series ([fl-pr][fl-pr], [logic-ipad][logic-ipad], [bw-notes][bw-notes]) |
| CC data | Envelopes per clip, no CC lane shapes | **REAPER** CC lanes with linear/bezier ramp shapes; **FL** event editor + LFO tool + Interpolate ([fl-lfo][fl-lfo], [reaper-bez][reaper-bez]) |
| Automation modes | Implicit touch (mouse) / latch (controller) | **REAPER**: Trim/Read, Read, Touch, Latch, **Latch Preview**, Write; **Bitwig**: Latch, Touch, Write ([tuts-reaper][tuts-reaper], [bw-auto][bw-auto]) |
| Automation objects | Track-bound lanes; Lock Envelopes | **REAPER automation items** (pooled, loopable, with LFO generator); **FL automation clips** in the playlist, triggerable from notes ([kvr-ai][kvr-ai], [fl-ac][fl-ac]) |
| Segment shapes | Straight or ⌥-curve | **REAPER** per-point shape: linear, square, slow start/end, fast start, fast end, **bezier with tension**; **Bitwig** ⌥-drag on a point shapes both neighbours ([reaper-bez][reaper-bez], [bw-auto][bw-auto]) |
| Relative automation | Clip envelopes (modulate) only | **Bitwig** relative automation lanes on top of absolute; **REAPER** Trim mode ([bw-auto][bw-auto]) |
| Modulation vs automation | Separate: LFO devices + Max for Live; no modulators drawn on lanes | **Bitwig unified modulation**: any modulator on any parameter, shown on the control ([bw-um][bw-um]); **REAPER** parameter modulation/link ([sos-pm][sos-pm]) |
| Session automation | Only clip envelopes | **Bitwig** records clip automation from the launcher ([bw-auto][bw-auto]) |

User voice: forum wishlists name latch/trim modes, grid-based breakpoints and better curves ([forum-wish][forum-wish], [kvr-modes][kvr-modes]); single users call the piano roll "poor" next to its audio editing ([elek][elek]); reviews call Live 12's MIDI tools the biggest addition but note some clunky execution ([sonicscoop][sonicscoop], [gearnews][gearnews], [mr-review][mr-review], [sos][sos]). Live 12 fixed part of the gap (scale awareness, Transform/Generate, stacked Clip+Device, Arrangement mixer).

---

## 3. Options compared + recommendation

**Layout**

| Option | For | Against |
|---|---|---|
| A. Pixel-faithful Live clone | zero learning curve | trade-dress risk (D6), inherits Live's flaws |
| B. Same **panel topology & behaviour**, own visual language (tokens) | muscle memory works; D10 satisfied; D6-safe | needs our own visual identity |
| C. Free-form dockable panels (Bitwig/REAPER-like) | flexible | breaks D10 baseline; more UX surface to test |

**Recommend B**, with C as a later option (panels already modelled as a tree, D9).

**Piano roll** — recommend one note model with **per-note expression lanes for every instrument** (Bitwig), Operators (chance, repeat, occurrence, recurrence), ghost notes from any tracks (FL), scale snap + shading + chord stamp (FL/Logic), time handles on selections (Logic), CC lanes using the same lane engine as automation.

**Automation** — recommend REAPER's mode set (Read, Touch, Latch, Latch-Preview, Write, Trim) per track with a global override; **automation items** (pooled, loopable clips of automation that live on lanes, can also sit inside clips); per-segment shapes (linear, hold, slow/fast, bezier-with-tension); absolute + relative lanes.

**Envelopes / modulation** — recommend **one lane model** for automation, clip envelopes, MIDI CC, per-note expressions, modulation and shaper lanes (D17). Modulators (LFO, envelope, step, random) can be dropped on a lane or onto a control and are drawn as an overlay (D12 node view shows the same wires).

**Motion** — keep Live's immediacy for direct manipulation (drag, scrub, draw: 0 ms) and add short, interruptible transitions for panel show/hide and view swaps (R9 sets values).

**Key commands** — ship a default keymap that follows Live's *functional* bindings (Tab, B, A, ⌘E, ⌘J …) plus a REAPER-style fully remappable action list, all actions exposed over MCP (D13).

---

## 4. Experiment

**Built:** `experiments/R1-ableton-study/` — annotated layout map:
- `layout-map.svg` — our own schematic of the window topology with region IDs, default sizes (estimates), toggles and states.
- `README.md` — region table (ID, role, default size, min/max, states, toggle key, 3DAW deviation), state machine of the bottom Detail area, transition table.

**Run:** open `experiments/R1-ableton-study/layout-map.svg` in a browser (no build).

**Measured result:** *not measured yet.* Screenshot access to the running Live 12 was requested in this session; macOS Screen Recording/Accessibility permission was not granted to the Claude app, so all sizes are estimates (±20 %).
**Black-box tests (D25), built; A4, A5, A7, A8 and device latency ran on 2026-12-05 (§4.1):** `experiments/R1-ableton-study/analyse_render.py` (stdlib Python)
analyses WAVs exported from Live. Commands: `envelope`, `fit` (linear-amplitude vs linear-dB vs S-curve), `smoothing`
(10–90 % step time) and `onset` (latency/PDC). Self-test on synthetic files: it picked a linear-dB ramp out of the three
models (0.40 dB rms error vs 12.7 / 10.5 dB), measured a 5.00 ms step as 5.00 ms, and found a 128-sample onset at
exactly sample 128. The README specifies 9 audio tests: A1–A3 automation segment and curve shapes, A4 automation
smoothing, A5–A6 fades and crossfades, A7 PDC, A8 launch timing, A9 tempo ramps. It also specifies 5 UI timing tests
(U1–U5) by frame-counting a 60 fps screen recording.
*Blocker:* the Claude app lacks macOS Screen Recording/Accessibility permission (two access requests failed), a
`screencapture` call was refused, and no LiveBridge MCP tools are connected. Claude therefore can't build the test sets
in Live or export them. A person can make the renders by hand, or grant the permissions and connect LiveBridge. The
results then replace §2.11, §2.12 and the open §5.8 defaults (segment law, smoothing time, fade shapes).

**Next step (to close the experiment):** with permission granted, take screenshots of Live 12 at 100 % zoom on a 1512×982 pt window in 6 states (Session default, Arrangement default, browser hidden, detail full-height, Clip+Device stacked, mixer in Arrangement), measure each region to ±1 pt, update the table in `README.md` and `design/tokens.json` (`layout.*`). Timing of the clip-launch blink to be measured from a 60 fps screen recording at 120 BPM. This is observation of the UI only (D2).

### 4.1 Measured via LiveBridge, 2026-12-05

**Set-up.** Live **12.2.7 Suite** on this Mac (not 12.4.5), 48 kHz engine, reached through LiveBridge (A6). A new,
untitled scratch set; Jorik's sets were never opened. Master at −30 dB for the speakers; measurements tap the track
(post-mixer) or the master, so the master level only shifts absolute levels. Renders are real-time
`live_record_resample` passes (Live's API has no export). Copies of the renders and the small analysis scripts are in
`experiments/live-scratch/` (git-ignored). Test signals were our own: a 1 kHz sine at −6 dBFS (audio clip, or Operator
in fixed-frequency mode at 1000 Hz), and single-sample clicks at −6 dBFS. UI-timing tests U1–U5 were skipped (D36, A6).

**What the Live API allows on 12.2.7** (this decides which tests could run):
- Envelopes can only be written as **steps** (`Envelope.insert_step`). A gap between two steps holds the envelope's
  previous value, so a drawn ramp is impossible. Breakpoints (`create_event`) need **Live ≥ 12.3**, which this Mac lacks.
- Envelope events can be read. Each event has `time`, `value` and `control_coefficients {x1, y1, x2, y2}`, which is a
  **cubic Bézier per segment**. A straight segment is (0.5, 0.5, 0.5, 0.5). The coefficients are read-only.
- **Gain envelopes store linear amplitude**, not the knob value. Utility Gain: 0 dB → 1.0, −20 dB → 0.0994,
  −40 dB → 0.00994. Track fader: 0 dB → 1.0, −20 dB → 0.099994, −40 dB → 0.01. The knob range (−1…1 for Utility,
  0…1 for the fader) is only the UI mapping.
- `duplicate_clip_to_arrangement` dropped the clip's envelopes (`has_envelopes` false on the copy).
- Envelopes written on an **unwarped** audio clip were **not applied** during playback (the parameter stayed put). The
  same envelope worked once the clip was warped, and it worked on MIDI clips. A4 therefore used Operator on a MIDI track.

**Parameter laws** (read from `str_for_value`, exact):

| Knob | Law |
|---|---|
| Track fader (0…1) | 0.85 = 0 dB, 1.0 = +6 dB; **linear in dB, 40 dB per unit, from 0.4 (−18 dB) up**; below that it bends: 0.35 −20.6, 0.25 −28.8, 0.15 −41.0, 0.05 −57.2, 0.025 −62.1, 0 −inf |
| Utility Gain (−1…1) | 0 = 0 dB, 1 = +35 dB; **linear in dB, 35 dB per unit, from −0.5 (−17.5 dB) up**; below that it bends: −0.6 −21.4, −0.8 −33.5, −0.9 −45.7, −0.95 −57.8, −1 −inf |
| Pan | hard-panned click = −33.0 dBFS where the centred track gives −36.0 dBFS per channel: **centre is unity per channel, hard pan +3 dB** (constant power) |

**A4 automation smoothing** (`renders/A4-steps.wav`). Operator 1 kHz → Utility, with clip-envelope steps on Utility
Gain (0 ↔ −20 dB, 0 → −40 dB) and then on the track fader (same steps). 18 steps measured:

| Measure | Utility Gain | Track fader |
|---|---|---|
| 10–90 % time | 2.00–2.02 ms (20 dB), 1.92 ms (40 dB) | 2.00–2.02 ms (20 dB), 1.96–1.98 ms (40 dB) |
| 1–99 % time | 3.46–3.50 ms | 3.48–3.50 ms (40 dB: 3.29–3.35) |
| Start relative to the breakpoint | −1.88 ms (down), −1.40…−1.71 ms (up) | same |

- The gain moves in **24-sample blocks (0.5 ms at 48 kHz)**, about 8 blocks per step. The jumps sit at block borders,
  and one border falls on the breakpoint itself.
- The ramp is **centred on the breakpoint**: it starts about 4 blocks early and ends about 4 blocks late. So Live
  evaluates automation with look-ahead.
- In dB the ramp is S-shaped. For example, the per-block levels of a 0 → −40 dB step are
  0, −2.2, −6.0, −11, −18, −25.5, −33, −39, −40 dB.
- Ramp time does not depend on step size (20 or 40 dB) and is the same for Utility and the fader.
- Whether the gain also interpolates *inside* a block can't be resolved at this signal-to-noise ratio.

**A5 clip-edge fades** (`renders/A5-edgefade.wav`). An unwarped Arrangement clip of a 2 s cosine that starts and ends at
full amplitude:
- Live adds a fade of **exactly 192 samples (4.00 ms)** at both edges.
- Normalised gain every 24 samples: 0.056, 0.168, 0.322, 0.504, 0.685, 0.837, 0.948, 1.0.
- The best simple fit is **smoothstep 3t²−2t³** (rms error 0.008). Raised cosine gives 0.013, linear 0.061.
- The ends are not flat: the first samples rise by 0.00234 per sample, about 0.45× the slope of a linear ramp.
- The fade does not depend on tempo (60 BPM here). The fade-length/curve controls of Live's Fades are not in the
  12.2 API, so long fades and their curve settings were not measured.

**A7 plug-in delay compensation** (`renders/A7-pdc.wav`, `A7-pdc-dryonly.wav`).
- The same click file played on two tracks, hard left (dry) and hard right (Limiter at 6 ms look-ahead, 256 samples,
  plus Compressor at 10 ms look-ahead, 480 samples, so **736 samples** in total). The master was resampled.
- Both channels show the clicks at **exactly sample 24 000, 72 000, 120 000, 168 000**, the same positions as in the
  source file. PDC is **sample-exact**, and the recording itself has 0 samples of offset.
- Control render with the delayed track muted: the right channel is silent, so the left and right channels really
  are the two different paths.

**A8 launch timing.** A Session clip launched mid-bar with 1-bar quantization started at **sample 192 000 exactly**
(bar 2 at 60 BPM, `renders/A4-steps.wav`).

**Device latency** (`Device.latency_in_samples`, 48 kHz, default settings unless noted; the value updates one tick
after a change):

| Latency | Devices |
|---|---|
| 0 | Align Delay, Amp, Auto Filter, Auto Pan, Beat Repeat, Cabinet, Channel EQ, Chorus-Ensemble, Delay, Drum Buss, Dynamic Tube, Echo, EQ Eight (also with Oversampling on), EQ Three, Filter Delay, Glue Compressor, Grain Delay, Hybrid Reverb, Multiband Dynamics, Pedal, Phaser-Flanger, Resonators, Reverb, Roar, Shifter, Utility, Vocoder |
| 3 | Saturator |
| 5 | Overdrive |
| 64 | Corpus, Redux |
| 144 (3 ms) | Vinyl Distortion |
| 240 (5 ms) | Erosion |
| 1280 (26.7 ms) | Spectral Time |
| 1536 (32 ms) | Spectral Resonator, Auto Shift |
| Limiter | Look-ahead "1.5 ms" → **64**, "3 ms" → **128**, "6 ms" → **256** (powers of two, not the labelled ms); True Peak mode +6 (64 → 70) |
| Compressor | Look-ahead 0 / 1 / 10 ms → **0 / 48 / 480** |
| Gate | Look-ahead 0 / 1.5 / 10 ms → **0 / 72 / 480** (default 1.5 ms) |

**Could not be measured through LiveBridge on 12.2.7**
- A1 / A2: straight-segment law. Needs two-breakpoint ramps, i.e. Live ≥ 12.3 (`create_event`).
- A3: curved segments. Needs ramps, and writable `control_coefficients`.
- A6: crossfades. The API has no clip fades or crossfades.
- A9: tempo ramps. The API has no tempo automation.
- Long clip fades with curve settings.
- All panel sizes in §2.11. They stay estimates, since D36/A6 dropped UI measurement.

The storage model makes one segment law likely: linear in stored *amplitude*, bent by the Bézier. This is
**unverified until A1 runs on 12.3+**.

---

## 5. Proposed SPEC text (§5)

### 5.0 Window & panels
**Behaviour.** One main window. Regions: `ControlBar` (top), `Overview` (Arrangement only), `Browser` (left), `Main` (Session or Arrangement), `Detail` (bottom; Clip, Device, or both stacked), `Info` + `StatusBar` (bottom). Every region can be shown/hidden by a key and an MCP call, and resized by its divider; sizes persist per project and per user. Default keymap follows Live's functional bindings (§2.10); every action is remappable.
**Data model.** Panel layout is *user-local* view state, not CRDT project data (D14); collaborators' panel state is never synced, only presence (what they look at).
**UI.** Region sizes come from `design/tokens.json` `layout.*` (filled by R1 measurement). Divider drag is 1:1, 0 ms. Show/hide uses the `motion.panel` token (R9); reduced-motion = 0 ms.
**MCP.** `ui.panel.set(id, visible, size)`, `ui.panel.get()`, `ui.view.focus(id)`; every panel and divider is a node in the UI tree (D13).
**Tests.** MCP test toggles every panel in all combinations and checks no overlap / min sizes; screenshot golden per state.

### 5.1 Session view
Tracks × scenes grid of clip slots; one clip per track; launch/stop per slot, track and scene; global launch quantization; follow actions; scene tempo/signature; Arrangement Record captures launches; Back to Arrangement. Armed slots show a tempo-synced pulse until their quantize point (`motion.launch-pulse`, beat-synced). Track width resizable down to launch-buttons-only.

### 5.2 Arrangement view
Linear lanes; track headers on the right with inline mixer; Overview strip; Follow with auto-pause on edit; grid narrow/widen/triplet/snap/fixed-adaptive; zoom (Z/X/H/W, ⌘-scroll); automation lanes under each track; optional mixer at bottom. Clips can carry automation items (§5.8).

### 5.3 Browser
Sidebar (Collections, Library, Places) + list + preview; tags, filters, similarity search; tempo-synced preview; drag to any lane, slot or chain. All items addressable via MCP (`browser.search`, `browser.load`).

### 5.4 Detail view
Clip and Device views stackable; full-height toggle; left property panels foldable; editor tabs Notes / Audio / Lanes. Selection drives content.

### 5.5 Device chain
Horizontal chain; MIDI FX → instrument → audio FX; fold per device; racks with chains and macros; one click flips rack to node view (D12, §6).

### 5.6 Mixer
Per track: meter (peak+RMS), volume, pan (stereo/split), mute, solo, arm, sends (pre/post), track delay, perf meter; available in Session and Arrangement; sections toggle individually.

### 5.7 Piano roll (beyond Live)
- Note model: pitch, start, length, velocity, release velocity, **chance**, **velocity range**, **operators** (repeat n + velocity curve, occurrence condition, recurrence mask ≤ 16 loops), **per-note expression curves** (micro-pitch ±48 st, gain, pan, timbre, pressure, any mapped parameter) for **every** instrument; MPE / MIDI 2.0 per-note output where the target supports it, else rendered to channel-rotated MIDI.
- Lanes under the grid: velocity, chance, any expression, any CC — all use the shared lane engine (§5.8).
- Context: ghost notes from any selected tracks/clips (read-only, tinted), multi-clip editing without the 8-clip limit, edit any layer's lanes.
- Harmony: clip/project scale; snap-to-scale on entry (toggle), shading, fold to scale; chord stamp + chord progression helper; strum/arp as non-destructive transforms (§MIDI tools).
- Tools: draw, paint (series), slice along a line, time handles (stretch/compress a selection in time, Logic-style), legato, quantize with strength/swing.
- **Tests:** MCP scripted edits produce exact note JSON; golden-MIDI export.

### 5.8 Automation & envelopes (beyond Live)
- **One lane model** (`Lane{target, kind: absolute|relative|modulation|expression|shaper, points[], items[]}`) used by track automation, clip envelopes, CC, per-note expression and shaper lanes (D17).
- Point → segment shape: `linear | hold | slow | fast-start | fast-end | bezier(tension −1…1)`; ⌥-drag bends a segment, ⌥-drag on a point bends both neighbours; Insert Shape (sine, tri, saw, square, ramp, ADSR, random) tempo-synced.
- **Automation items**: clip-like objects on a lane; pooled (edit one, all copies change) or unique; loopable; generator option (LFO/shape) that can be baked.
- **Modes** per track + global override: Off, Read, Touch, Latch, Latch-Preview, Write, Trim (relative). Manual override → "re-enable" indicator (Live behaviour kept).
- Relative lanes stack on absolute (Trim). Modulators (LFO, envelope follower, step, random, note expression) attach to any parameter and draw as an overlay on its lane.
- Session clips record automation into their own items (Bitwig-style).
- **Engine:** sample-accurate evaluation (R3); lanes compiled to RT-safe segment tables, no allocation on audio thread.
- **CRDT:** points keyed by stable IDs + fractional time; concurrent edits merge per point; live-write by one user locks that lane for others with presence colour (R6 to confirm).
- **MCP:** `lane.list/get/set_points/insert_shape/add_item/set_mode`.

### 5.9 Animations & transitions (with R9)
Direct manipulation (drag, draw, scrub, divider) is always 0 ms. Panel show/hide, view swap, detail stack/unstack, rack⇄node flip use R9 motion tokens, are interruptible and respect reduced motion. Tempo-synced feedback (launch pulse, metronome) is beat-locked, not time-locked.

---

## 6. Open questions / new decisions needed

1. **D6 vs D10 tension** — "match Ableton's base layout" vs "no layouts-as-trade-dress". Proposal: D10 is read as *panel topology and behaviour*; visual styling (colours, shapes, icons, typography) is our own from tokens. Needs Jorik's OK as a new decision.
2. **Default keymap** — copy Live's functional shortcuts as the default, or ship a neutral default plus an optional "Live-style" preset? (Proposal: Live-style preset, neutral naming; key bindings are functional but get a legal check.)
3. **Track header side** — Live puts Arrangement headers on the right; Bitwig/Logic/REAPER on the left. Keep right for D10, offer a toggle?
4. **Clip envelopes vs automation items** — proposal replaces Live's two systems with one lane model; `.als` import (R10) must map clip envelopes → relative/absolute lanes. Confirm.
5. **Per-note expressions for non-MPE plugins** — render by channel rotation (MPE) or per-note CLAP events only? Needs R5 input.
6. **Measurement** — A6 dropped UI measurement, so §2.11 stays estimates unless Jorik wants screenshots for the default-workspace tokens. Audio measurements: A4, A5 (edge fades), A7, A8 and device latency are done (§4.1).
7. **A1–A3, A6, A9 need Live ≥ 12.3.** On 12.2.7 the API writes only step envelopes, and it has no fades, crossfades or tempo automation. Run A1–A3 on a machine with Live 12.3+ (LiveBridge `mode="events"`), or make those renders by hand. Until then the §5.8 segment default stays a proposal.
8. **Smoothing target for R3**: Live ramps a gain step over ≈ 3.5 ms in 0.5 ms blocks, centred on the breakpoint (look-ahead). Should 3DAW copy this behaviour (same feel when Live users switch), or do per-sample ramps from the breakpoint (no look-ahead, sample-exact)? Proposal: per-sample, an S-curve of 4 ms, centred via the graph's look-ahead when the lane is known in advance. *Decision needed.*
9. **Default clip-edge fade**: Live applies 4.00 ms with a smoothstep-like curve. Proposal: same length and curve as 3DAW's default anti-click fade.

---

[concepts]: https://www.ableton.com/en/live-manual/12/live-concepts/
[arr]: https://www.ableton.com/en/live-manual/12/arrangement-view/
[session]: https://www.ableton.com/en/live-manual/12/session-view/
[clip]: https://www.ableton.com/en/live-manual/12/clip-view/
[midi]: https://www.ableton.com/en/live-manual/12/editing-midi/
[auto]: https://www.ableton.com/en/live-manual/12/automation-and-editing-envelopes/
[mix]: https://www.ableton.com/en/live-manual/12/mixing/
[keys]: https://www.ableton.com/en/live-manual/12/live-keyboard-shortcuts/
[instr]: https://www.ableton.com/en/live-manual/12/working-with-instruments-and-effects/
[browser]: https://www.ableton.com/en/live-manual/12/working-with-the-browser/
[relnotes]: https://www.ableton.com/en/release-notes/live-12/
[mr-guide]: https://www.musicradar.com/news/ableton-live-12-guide
[mr-review]: https://www.musicradar.com/reviews/ableton-live-12-suite-review
[sos]: https://www.soundonsound.com/reviews/ableton-live-12
[sonicscoop]: https://sonicscoop.com/?p=95767
[gearnews]: https://www.gearnews.com/ableton-live-12-review
[elek]: https://www.elektronauts.com/t/ableton-live-12/203153?page=110
[forum-wish]: https://forum.ableton.com/viewtopic.php?p=1343563
[forum-session]: https://forum.ableton.com/viewtopic.php?p=1055608
[kvr-modes]: https://www.kvraudio.com/forum/viewtopic.php?p=8014867
[bw-notes]: https://www.bitwig.com/userguide/latest/working_with_note_events
[bw-ops]: https://www.bitwig.com/userguide/latest/operators
[bw-auto]: https://www.bitwig.com/userguide/latest/automation
[bw-um]: https://www.bitwig.com/userguide/latest/the_unified_modulation_system
[fl-pr]: https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/pianoroll.htm
[fl-ac]: https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/playlist_automationclip.htm
[fl-lfo]: https://www.image-line.com/fl-studio-learning-content/fl-studio-online-manual/html/automation_eventeditor_lfo.htm
[logic-sq]: https://help.apple.com/logicpro/mac/10.1/en.lproj/lgcpf4f544d2.html
[logic-ipad]: https://support.apple.com/guide/logicpro-ipad/lpip2bd3cd79/ipados
[tuts-reaper]: https://music.tutsplus.com/how-to-use-reaper-automation-and-envelopes--cms-107723t
[reaper-bez]: https://reaper.blog/2017/03/bezier-curves/
[kvr-ai]: https://www.kvraudio.com/forum/viewtopic.php?p=6875106
[sos-pm]: https://www.soundonsound.com/techniques/parameter-modulation
