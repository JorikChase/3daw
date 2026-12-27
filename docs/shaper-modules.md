# Shaper modules (D62)

D62: every ShaperBox-class tool that 3DAW does not already have becomes a **module on the one
shape engine** (`src/dsp/shaper.zig`). A module plugs into a shaper device in the rack (the
default), a track's timeline lanes and a single clip's lanes. Everything here is our own code,
modelled on observed behaviour and the R16 survey (`R16-sources/shaper-survey.md`), not on
anyone's art or code (D2, D6).

## 1. Inventory

ShaperBox 3 ships 11 "shapers" (time, pitch, drive, noise, reverb, filter, liquid, crush, volume,
pan, width) and two tools (compressor, oscilloscope) (SB3M p.2-3). Against 3DAW on 2026-12-07:

| Module | 3DAW before D62 | Decision | What it is now |
|---|---|---|---|
| Volume | shape target `volume` (M2) | **reused** | unchanged; module kind `volume` |
| Pan | shape target `pan` (M2) | **reused** | unchanged; module kind `pan` |
| Filter | shape target `filter_cutoff` (M2, 2-pole LP) | **reused** | unchanged; module kind `filter_cutoff` |
| Time | shape target `time` (M2, R7 lookback ring: stutter, reverse, tape-stop) | **reused + extended** | new *Range* param: Linked (the R7 cycle window), Fine 2.5 / 10 / 20 ms (wow, vibrato, chorus wobble) or Look back (§7); *Dry* blends the input in |
| Width | — (no M/S device) | **built** | M/S, only the side is scaled (mono-safe): y 0 = mono, ½ = as is, 1 = *Max width* (100–400 %); output trim |
| Drive | Saturator device (`dsp/sat.zig`, 4× OS, 32-sample latency), only LFO-modulatable (D52) | **built, reusing the saturator's curves** | `sat.shape` (Soft / Hard / Tube / Fold) with drive = amount × *Drive* dB; no oversampling so the module stays zero-latency |
| Crush | — | **built** | bit depth 24 → *Bits* and sample-and-hold 1× → *Downsample* (geometric) with the amount; optional anti-alias (4-pole low-pass at the held rate's Nyquist before the hold and after it) |
| Liquid | — (no chorus / flanger / phaser) | **built** | *Mode* chorus (5–25 ms) / flanger (0.25–8 ms) / phaser (6 all-pass stages, 100 Hz–6 kHz); the curve sweeps delay or corner; *Feedback*, *Mix*, *Spread* (right channel follows the curve up to ½ cycle later) |
| Pitch | Tune (pYIN + PSOLA, monophonic, needs f0) and M4 warp transpose (offline stretch) | **built** (Tune's PSOLA not reused, see below) | dual-head delay-line shifter (polyphonic, zero latency): y ½ = no shift, 1 = +*Range*, 0 = −*Range* semitones, *Snap* to semitones, *Grain* 20–100 ms, *Mix* |
| Noise | — | **built** | song-position white noise × amount × *Level*, *Colour* (one-pole darkening, RMS kept), *Stereo* (mono → independent), *Follow* (scaled by the input envelope) |
| Reverb | — | **skipped for now** | the native reverb is being built in its own session (D61); a reverb module (shaped send + volume) wraps that DSP when it lands |
| Compressor (tool) | Compressor device (M5) | **skipped (have)** | — |
| Oscilloscope (tool) | — | **built as UI** | before / after scope behind every module lane (Lane Stack, §4) |
| Stretch | M4 stretch (clip warp) | **skipped (have)** | shaped playback speed is the time module; warp stays clip-level |
| "Any parameter" | LFO / random modulators with routes (M3, D52) | **skipped (have)** | — |

Why not Tune's PSOLA for the pitch module: PSOLA needs a detected f0 per period and is monophonic;
ShaperBox's pitch shaper is used on drums, chords and full mixes. A dual-head delay-line shifter
works on anything at zero latency. Its known cost is the "vintage" grain colour (comb-like
smearing at large shifts). A "Vocal" algorithm using the Tune shifter is a follow-up.

## 2. Model

- **Module = `Shape`** (`core.project`): curve + `target` (module kind) + depth / rate / phase +
  module params `p[4]` in real units of `moduleSpecs(target)` (the same `fx.Spec` tables the M5
  devices use: ranges, log/choice/toggle, `automatable`).
- **Shaper device** (rack, the default): its first module is `Device.shape` (+ `shape_on`); every
  further module is a `Lane` with `host = device id`. Modules run **in series in lane order**.
  A v1 shaper device is a one-module device; no migration.
- **Timeline lanes**: the same module kinds as track lanes (`clip = none`) and clip-pinned lanes
  (`clip = id`), unchanged from M2 apart from the new kinds.
- **Params are first-class targets (D51)**: depth 0, phase 1, `p[i]` at `params.shaperParam(i)`
  (= 2 + i). Owner = the device (first module) or the hosted lane. Automation and modulator
  routes work on them (engine: `Kind.shaper{ idx, field = shaper_param, p, spec }`). Timeline and
  clip lanes are curves already and are not param owners.

**Commands** (each one undo step and one shared-session op; MCP tool name in brackets):

| Command | MCP tool | What |
|---|---|---|
| `add_shaper_module{device, target, index?}` | `shaper_module_add` | add a hosted module (rest shape, default params) |
| `move_shaper_module{lane, index}` | `shaper_module_move` | reorder among the device's hosted modules |
| `set_shaper_param{target, param, value}` | `shaper_param_set` | one param, real value, clamped (choices / toggles round) |
| `set_shape{target, shape}` | `shape_set` | as before; `p` omitted (all 0) = the kind's defaults |
| `add_shaper_lane{track, clip?, target}` | `lane_add` | as before; any module kind, rest shape |
| `set_lane_on{lane, on}` | `lane_set_on` | a lane / module on-off; given a shaper device id, its first module |
| `remove_lane`, `remove_device` | | a device takes its hosted modules (and their automation) with it |

**Project file** version 5: `Shape.p`, `Lane.host`, `Device.shape_on`. Older files load with
default params and no hosted modules. **Collab**: the Loro schema reflects over the core structs,
so `p`, `host` and `shape_on` sync without schema changes; module order is the lane order list.

## 3. DSP

All modules share the M2 kernel contract: clocked by absolute song position (device and lanes stay
in phase, clip lanes anchor at the clip), control evaluated per sample from the curve
(sample-accurate), no allocation / locks / syscalls in `processAt`, live edits ramp over 5 ms.

| Kind | Control from curve y (depth d) | Rest (flat default) | State |
|---|---|---|---|
| width | `widthFactor(y, d, max)` | y ½ | none |
| drive | amount `a = d·y`; wet = Mix·min(1, 8a) | y 0 (bit-exact dry) | none |
| crush | `a = d·y`; bits = 24 − a(24 − Bits); hold = Downsample^a | y 0 (bit-exact dry) | hold phase, 2×2 SVF per channel |
| liquid | `0.5 + d(y − ½)`, smoothed 1 ms per channel | y ½ (colours at any position: Mix sets it) | 30 ms delay line, 6 all-pass states |
| pitch | st = d·Range·(2y − 1) (snapped), smoothed 1 ms; below ½ st fades to dry | y ½ (bit-exact dry) | 110 ms delay line, head phase |
| noise | `a = d·y` × Level × follow | y 0 (bit-exact dry) | colour filter, envelope |
| time (fine) | lookback = d·(1 − y)·range | y 1 | the M2 ring |
| time (look back) | lookback = d·(1 − y)·cycle; Dry = 0..1 of the input | y 1 | the M2 ring |

**Changes while playing.** Same kind and same choice/toggle params: the controls blend over the
ramp. Same kind with a different mode/toggle (e.g. flanger → phaser): a dip to silence at mid-ramp
and back (5 ms), so state never jumps audibly. Different kinds: the two outputs crossfade (each
kind keeps its own state). A kind that sat out a block restarts from rest.

**Offline == realtime.** Noise is a hash of the song sample index, so a render from any start
position is the same noise; every kind is block-size independent (test renders one block vs
uneven engine blocks, bit-identical). The delay lines (liquid, pitch) are allocated in `prepare`
for every shaper box (≈ 0.3 MB at 48 kHz), so switching kinds never allocates.

**Tests** (`src/dsp/shaper.zig`, `src/engine/tests.zig`, `src/core/project.zig`,
`src/io/project_file.zig`, `src/mcp/codec.zig`):
- every module at rest is bit-exact dry (except liquid, by design);
- width, drive, crush (bits, hold), liquid (static flanger / chorus / phaser with feedback)
  against analytic references at ≤ −120 dBFS;
- crush anti-alias: a 14 kHz sine held ×8 folds to 2 kHz at −13.7 dB without and −82.6 dB with
  the anti-alias filter;
- pitch: a 440 Hz sine at ±12 st peaks at 880 / 220 Hz (440 Hz is −63 dB or lower);
- noise: position-locked (render from sample 3000 equals the tail of a render from 0), uniform;
- time fine range: a flat curve is an exact 480-sample lookback;
- offline == realtime for every kind; kind / mode / param changes mid-block stay click-free;
- engine: device (volume) + crush → liquid → pitch modules == the DSP chain bit-exact; module
  on/off; automating a module param changes the output, realtime (odd blocks) == offline.

## 4. UI

**Device: R16 Lane Stack** (`devices_ui.shaperBody`, helpers in `shaper_ui.zig`), top to bottom:

1. The selected module's chips: `~` (edit points), kind (click = next kind, shift-click = back;
   params reset to the kind's defaults, the curve stays), rate, Depth, Phase.
2. The selected module's params as small sliders (click sets, drag adjusts, shift = fine,
   double-click = default; choices cycle and toggles flip on click). One `set_shaper_param` per
   gesture (coalesced), so one undo step per drag.
3. One lane per module in processing order. Header: colour bar, on/off dot, kind label, `x`
   (remove; hosted modules only); clicking the header selects the module. Graph: the **before**
   (grey) and **after** (module colour) scope — peak |in| / |out| folded over one cycle, written
   by the audio thread into 64 bins per module (atomic, no locks) and read by the UI through
   `View.shaper_scope` — then the curve, and the point handles when the module is selected.
4. `+ Module`: opens one chip per kind; picking one adds it at the end (`add_shaper_module`).

**⌘K**: "Shaper: Volume" … "Shaper: Noise" in the Devices section. Running one adds that module
to the selected shaper device on the selected track, else to the track's last shaper device,
else creates a shaper device whose first module is that kind (two undo steps in that last case),
and selects the new module.

**Arrangement**: track and clip lanes draw in their kind's colour; the kind chip walks all ten
kinds. Hosted modules never draw on the track row (they live in the device).

**D57**: every new control is a kit node with a role, so the generic hover / pressed / focus
overlay and cursors apply (`shaper_param` = value cursor, the rest = buttons).

**MCP tree ids** (device `D`, hosted module lane `M`):

| Id | Role |
|---|---|
| `device_panel.device.D.{select,target,rate,depth,phase}` | the selected module's chips / sliders (`value.module` names it) |
| `device_panel.device.D.param.N` | the selected module's param N (`value`: current, real, min, max, unit, display) |
| `device_panel.device.D.modules` | the stack (list, `value.count`) |
| `device_panel.device.D.{header,on,curve,point.N}` | the first module's lane |
| `device_panel.device.D.module.M.{header,on,remove,curve,point.N}` | a hosted module's lane |
| `device_panel.device.D.add_module`, `device_panel.device.D.add.<kind>` | the menu and its items |

| Kind | Colour token `shaper.<kind>` (provisional until R14) |
|---|---|
| volume | amber `#f2a33a` |
| pan | teal `#3ac2c2` |
| filter_cutoff | violet `#9a7bff` |
| time | magenta `#e04fd0` |
| width | green `#4fd67a` |
| drive | red-orange `#ff5a36` |
| crush | yellow `#e8d23a` |
| liquid | blue `#3a9bff` |
| pitch | rose `#ff7aa8` |
| noise | slate `#8a9bb0` |

## 4b. D63: the node-based shaper, what is in this round

D63 (Jorik, 2026-12-07) refines D62: every tool is a node, curves are nodes too, curves can be
driven from the timeline, editing stays easy and immediate, minimal and performant. This round
maps D63 onto the D62 work instead of restarting:

| D63 piece | Status | Where |
|---|---|---|
| Every ShaperBox-class tool as a node, all of them (not only the missing ones) | **done** for volume, pan, filter, time, width, drive, crush, liquid, pitch, noise: one node kind each on one kernel (existing DSP reused inside: R7 time ring, SVF filter, saturator curves) | `ShapeTarget`, `dsp/shaper.zig` |
| Curve nodes plugged into tool parameters | **done** via the existing D52 modulators: LFO / random / envelope follower / macro routes plug into any tool node's params (`params.shaperParam(i)`), automation too | M3 routes, engine `Kind.shaper.shaper_param` |
| A tool's curve driven from the timeline | **done**: `Shape.input` = a track lane, a clip-pinned lane, another module, an LFO or an automation lane drives the curve instead of its points (`set_shape_input`, MCP `shape_input_set`, the `IN` chip in the Lane Stack: click cycles own → lanes → LFOs → automation, shift = back) | core, `engine/graph.zig CurveInput`, `render.runShaper` |
| Preset curves with categories | **done**: 25 presets in 6 categories (gates, sidechain pumps, ramps, waves, stutters, steps); `set_shape_preset` keeps kind / params / depth / phase; `CURVE` chip menu in the Lane Stack; ⌘K "Curve: <name>" | `core.project.curve_presets` |
| Easy, immediate editing | the Lane Stack is the minimal default: click a lane to select it, edit points / bends in place, presets one click away; no separate node editor needed for simple use | `devices_ui.shaperBody` |
| Performant | graph compiled once per change (inputs resolved at compile: automation points pre-converted to samples), no allocation on the audio thread, sample-accurate curves and inputs, offline == realtime (tests) | engine |
| Node view for routing beyond the chain | **not yet** (see gaps) | — |

**CPU per node** (ReleaseFast, stereo 48 kHz, 512-sample blocks, bent eighth-note curve;
`zig build test-dsp -Doptimize=ReleaseFast`, test "D63 CPU per shaper node"):

| Node | % of one core |
|---|---|
| volume | 0.09 |
| pan | 0.14 |
| filter | 0.25 |
| time | 0.12 |
| width | 0.10 |
| drive | 0.34 |
| crush | 0.50 |
| liquid | 0.34 |
| pitch | 0.37 |
| noise | 0.17 |

## 5. Gaps and follow-ups

- D63 node view: the graph view (D12 node view of the shaper: free routing, parallel branches,
  one curve node feeding several tools, curve math nodes) is not built; the chain + `Shape.input`
  + modulator routes cover the minimal cases. Step-sequencer and envelope-follower *curve
  inputs* (as opposed to modulator routes) and a "stretch" node are follow-ups.
- Pattern bank (12 slots, MIDI-switched), rhythm layer, triggers (MIDI / audio transient), per
  module bands, point corner kinds and segment types (R16 B3) are not in this round.
- A curve input whose source is removed falls back to the shape's own curve (the id stays).
- Reverb module waits for the native reverb (D61).
- Pitch has one algorithm ("vintage" dual head); a Tune-based vocal algorithm is a follow-up.
- Drive has no oversampling (zero latency); aliasing at high drive is audible on bright material.
- Timeline / clip lanes' params are settable but not automatable (they are curves themselves).
- A hosted module whose device was removed by a concurrent peer stays as an orphan lane (silent).
- The Lane Stack has no drag-to-reorder yet (`move_shaper_module` exists for MCP); no Focus Canvas
  "expand" view (R16 alternative B); clip / track lanes show no scope.
- Module colours are tokens with defaults in `tokens.zig`; `design/tokens.json` does not list them
  yet (R14 owns the palette).

## 6. Assumptions (D62 decided without Jorik; say if not)

- A shaper device keeps `Device.shape` as its first module, so v1 devices need no migration;
  further modules are lanes hosted by the device (same object as timeline lanes, R16 A31).
- "Only the ones we don't already have": volume / pan / filter / time stay as they are (time
  gained a fine range); drive is a module even though the Saturator device exists, because a
  per-cycle drive shape is ShaperBox's point and the brief named reusing the saturator DSP.
- Pitch uses a zero-latency dual-head shifter, not Tune's PSOLA (monophonic, f0-driven).
- New modules rest transparent where the kind allows it (drive, crush, noise, pitch at 0 / ½);
  liquid always colours (its Mix is the amount), like the reference.
- Up = more effect for drive / crush / noise; ½ = neutral for the bipolar kinds (pan, width,
  pitch, liquid sweep).
- Pattern bank deferred: 12 slots × modules would make every `Device` heavy in the snapshot
  undo; it wants the R16 B5 map-by-id model first.

## 7. ShaperBox 3 in imported Live sets

When ShaperBox is not installed, `io/als_shaperbox.zig` reads the device's saved settings in the
set (VST2, VST3 and AU) and builds our shaper device with the same modules in the same order. The
VST3 / AU device stays beside it, bypassed, so an `.als` export still carries it. The importer reads
only the settings stored in the user's own set (D180); it contains no presets or code.

- Curve: x 0..8192 = one cycle; y −1..1. Time looks back (1 − y)/2 of a cycle; volume gain is
  (y + 1)/2. Width is ±0.55 of the side around the centre (fitted, approximate).
- Cycle lengths measured on a bounce: 1 beat, 1 bar, 8 bars. 1/2, 2 bars and 4 bars are assumed
  from their place in the list, and the import report says so. Any other length is reported and
  its module left out.
- An 8-bar cycle is imported as a free rate at the set's tempo: it does not follow tempo changes.
- Reported, not imported: separate low / high bands, triggered or free-running timing, the master
  mix, modules we have no counterpart for, and automation of its parameters that we cannot follow.

Kirchhoff-EQ gets the same treatment (`io/als_kirchhoff.zig`): when it is not installed, its saved
bands become our EQ. Frequency, gain and Q use the scales the plug-in itself displays. Reported, not
imported: dynamic bands, stereo placement, linear / mixed phase, filter types we lack; the slope of
its cut bands and the low-shelf type are assumed. The two EQs' curves are not compared by ear or null.
