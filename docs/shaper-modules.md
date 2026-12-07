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
| Time | shape target `time` (M2, R7 lookback ring: stutter, reverse, tape-stop) | **reused + extended** | new *Range* param: Linked (the R7 cycle window) or Fine 2.5 / 10 / 20 ms (wow, vibrato, chorus wobble) |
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

See `src/ui/shaper_ui.zig`. The device panel uses R16's **Lane Stack**: every module is a lane
(colour per kind, R16 B4), with the input waveform behind it and the before/after scope; a "+"
chip opens the module menu; ⌘K lists "Shaper: Time", "Shaper: Crush" … (adds the module to the
selected shaper device, or a new shaper device on the selected track). The same kinds are offered
for track and clip lanes in the arrangement. MCP tree ids: see §5 of this file's UI notes in code.

| Kind | Colour (provisional until R14) |
|---|---|
| volume | amber `#f2a33a` |
| pan | teal `#3ac2c2` |
| filter | violet `#9a7bff` |
| time | magenta `#e04fd0` |
| drive | red-orange `#ff5a36` |
| noise | slate `#8a9bb0` |
| width | green `#4fd67a` |
| crush | yellow `#e8d23a` |
| liquid | cyan-blue `#3a9bff` |
| pitch | rose `#ff7aa8` |

## 5. Gaps and follow-ups

- Pattern bank (12 slots, MIDI-switched), rhythm layer, triggers (MIDI / audio transient), per
  module bands, point corner kinds and segment types (R16 B3) are not in this round.
- Reverb module waits for the native reverb (D61).
- Pitch has one algorithm ("vintage" dual head); a Tune-based vocal algorithm is a follow-up.
- Drive has no oversampling (zero latency); aliasing at high drive is audible on bright material.
- Timeline / clip lanes' params are settable but not automatable (they are curves themselves).
- A hosted module whose device was removed by a concurrent peer stays as an orphan lane (silent).
