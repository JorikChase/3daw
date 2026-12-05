# R1 experiment: annotated layout map (Live-12-style baseline)

Open `layout-map.svg` in a browser. It is our own schematic (D6), drawn from the Live 12 manual and from watching
the app run. Nothing was taken from Live's binaries or artwork (D2). Colours come from `design/tokens.json`.

**Status:** sizes are **estimates** (±20 %, 100 % UI zoom, logical points, 1512 × 982 window). We could not measure
them because macOS Screen Recording permission was not granted to the Claude app in this session. See
"Measurement protocol" below. Report: `docs/research/R1-ableton-study.md`.

## Regions

| ID | Region | Default | Min / max | States | Toggle | 3DAW deviation (proposal) |
|----|--------|---------|-----------|--------|--------|---------------------------|
| R1 | ControlBar | h ≈ 30 | fixed | always | — | add presence avatars (D14), MCP status (D13) |
| R2 | Overview | h ≈ 16 | fixed | Arrangement only; hidden/shown | ⌘⌥O | also shows collaborators' viewports |
| R3 | Browser | w ≈ 260 (sidebar ≈ 110) | ≈ 150 … ≈ 50 % window | hidden · normal · full-height | ⌘⌥B / ⌘⌥5 | — |
| R4 | Main | fills the rest | — | Session ⇄ Arrangement | Tab | view swap gets `motion.view` (R9) |
| R4a | Arr. track | h ≈ 60 | folded ≈ 20 … full lane | folded · unfolded · lanes shown (A) | U, ⌥+/−, H | lanes hold automation items + modulation overlay |
| R4b | Automation lane | h ≈ 50 | ≈ 20 … ∞ | hidden · shown · own lane | A | unified lane model (SPEC §5.8) |
| R4c | Session column | w ≈ 95 | ≈ 40 (launch only) … ≈ 250 | — | drag, ⌥-drag all | — |
| R4d | Clip slot | h ≈ 18 | fixed per zoom | empty · stopped · playing · armed(blink) · recording | ↩ | pulse beat-locked |
| R5 | Track headers | w ≈ 210, right side | grows with mixer sections | sections on/off | View ▸ Mixer Controls | open question: left/right toggle |
| R6 | Info View | w = Browser, bottom-left | — | hidden · shown | View menu | doubles as MCP action hint ("this control = `tool.x`") |
| R7 | Detail | h ≈ 230 | ≈ 100 … full-height | hidden · Clip · Device · Clip+Device stacked · full | ⌘⌥3 / ⌘⌥4 / ⇧Tab / ⌘⌥E | stack/unstack animated; piano roll lanes extended |
| R7a | Clip left panels | w ≈ 200 | foldable each | folded · open; auto/horiz/vert | dbl-click title | — |
| R7b | Note lanes | h ≈ 50 | drag / ⌥-scroll | velocity · release · chance | lane selector | + per-note expression + CC lanes |
| R8 | StatusBar | h ≈ 20 | fixed | always | — | — |

Main area height = 982 − 30 − 16 − 230 − 20 ≈ 686 pt in the default Arrangement state.

## Bottom-area state machine

```
Hidden ──⌘⌥3──▶ Clip ──⇧Tab──▶ Device ──stack toggle──▶ Clip+Device
   ▲              │                │                         │
   └──drag to 0───┴────────────────┴──────────⌘⌥E (full) ◀───┘
Browser full-height ⇒ Info and Detail give up the left column.
```

## Transitions

| Event | Live 12 (observed) | 3DAW rule |
|---|---|---|
| Panel show/hide | 0 ms snap | `motion.panel` (R9), interruptible, reduced-motion = 0 |
| Session ⇄ Arrangement | 0 ms swap | `motion.view` crossfade/slide (R9) |
| Divider drag, draw, scrub | 1:1 | 1:1, never animated |
| Clip armed | blink until quantize point, tempo-synced | pulse, beat-locked |
| Follow scroll | page or continuous, no smoothing | continuous, 120 Hz (R4) |
| Zoom | stepwise / continuous, no tween | anchored at pointer, ≤ 1 frame latency |

## Measurement protocol (to replace the estimates)

1. Grant the Claude desktop app Screen Recording (System Settings ▸ Privacy & Security), or put your own screenshots in
   `experiments/R1-ableton-study/shots/` (they stay local and are not committed: they show Live's UI art).
2. Set Live 12 to 100 % zoom, window 1512 × 982, default Live set.
3. Capture 6 states: Session default · Arrangement default · browser hidden · detail full-height · Clip+Device
   stacked · Arrangement mixer shown.
4. Measure each region's edges to ±1 pt (Retina px ÷ 2). Update the table above and `design/tokens.json` → `layout.*`.
5. Record 5 s at 60 fps with a clip armed at 120 BPM, 1-bar quantize. Count frames per blink phase to get the launch-pulse
   timing.

## Black-box audio tests (D25) — ready, not yet run

D25 allows rendering audio through Live and analysing the output. Each test is a small Live set **we make ourselves**,
exported with File ▸ Export Audio/Video (WAV, 48 kHz, 32-bit float, no normalise, no dither). Put renders in
`experiments/R1-ableton-study/renders/` (not committed). Analyse with `analyse_render.py` (stdlib Python; run with
`python3 -I analyse_render.py <cmd> <wav>`). Self-test on synthetic WAVs: linear-dB ramp identified (0.40 dB rms error
vs 12.7 / 10.5 dB for the other models), a 5.00 ms 10–90 % step measured as 5.00 ms, a 128-sample onset found at
sample 128.

| # | Question | Set-up in Live | Command | Feeds |
|---|----------|----------------|---------|-------|
| A1 | Shape of a straight automation segment on gain | 1 kHz sine (Operator, sine, no env) → Utility; automate Utility Gain from −40 dB to 0 dB over 1 bar at 60 BPM | `fit --start 0.01 --end 3.99` | SPEC §5.8 segment default (linear in dB, amplitude, or parameter space?) |
| A2 | Same, on the mixer volume fader | as A1 but automate track Volume −40 → 0 dB | `fit` | fader law |
| A3 | ⌥-curved segments | A1 with the segment bent ¼, ½, max in each direction | `envelope` → plot, fit an exponent per bend | bezier/tension mapping |
| A4 | Automation smoothing / zipper | square steps −20 ↔ 0 dB every beat on Utility Gain; then on volume | `smoothing` | ramp time per parameter type, RT smoothing rule (R3) |
| A5 | Clip fade shapes | audio clip of constant sine; default fade-in 10 ms, then long fades with each curve setting | `envelope`, `fit` | §5.2 fade shapes |
| A6 | Crossfade shape (Arrangement, overlapping clips) | two sine clips, 1 beat crossfade | `envelope` | equal-power vs linear |
| A7 | Plugin delay compensation | click (1-sample impulse) on two tracks, one through a lookahead device (e.g. Limiter lookahead 6 ms) | `onset` per stem | PDC correctness target (R3) |
| A8 | Session clip launch timing | launch quantize 1 bar, Arrangement-record the launch, export | `onset` | quantize accuracy |
| A9 | Warp / tempo automation | tempo ramp 120 → 140 over 4 bars, click every beat | `onset` list | tempo-ramp maths |

UI timing tests (screen recording at 60 fps; frame-count):

| # | Event | Measure |
|---|-------|---------|
| U1 | Tab Session ⇄ Arrangement | frames from key-down to final frame |
| U2 | ⌘⌥B browser hide/show, ⌘⌥3/⌘⌥4 detail, stack toggle | frames to settle (expect 1) |
| U3 | Armed clip blink at 120 BPM | on/off phase length in frames |
| U4 | Follow scroll at page boundary | jump vs scroll, frames |
| U5 | Hover → Info View text | frames |

**Blocked in this session:** macOS Screen Recording and Accessibility are not granted to the Claude desktop app
(two `request_access` attempts), the auto-mode classifier refused a `screencapture` call, and no LiveBridge (`live_*`)
MCP tools are connected, so Claude can't build the test sets or export from Live by itself. To run: grant those permissions
(System Settings ▸ Privacy & Security ▸ Screen Recording / Accessibility ▸ Claude) and connect LiveBridge, or make the
renders by hand and drop the WAVs in `renders/`.
