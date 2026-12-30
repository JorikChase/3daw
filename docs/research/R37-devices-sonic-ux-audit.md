# R37 — Devices Sonic, Visual & UX Audit + Wave 2/3 Roadmap

**Status:** Wave 1 Audit & Engineering Blueprint (for Wave 2 FX Polish & Wave 3 Missing DAW Devices)  
**Audited sources:** `src/dsp/{reverb,delay,dyn,xover,sat,analysis,fx_bench}.zig`, `src/ui/{reverb_ui,fx_ui,console_fx,analysis_ui}.zig`, `src/core/{fx,project}.zig`, `src/engine/fx.zig`

---

## 1. Audit of Existing FX & Analysis Devices

### 1.1 Reverb (`src/dsp/reverb.zig`, `src/ui/reverb_ui.zig`, `src/core/fx.zig:276-332`)
- **What's strong:** 16-line Hadamard FDN with `f64` 19-band least-squares absorption EQ (`reverb.zig:215-360`), Hermite interpolation loss compensation, zero-latency dry path, RT-safe zero-alloc `process`, Pro-R 2-class display with live spectrum + audio-clock-aged decay trails (`reverb.zig:1029-1080`).
- **Sonic / DSP gaps:**
  1. **Un-smoothed `post` biquad jumps (`reverb.zig:759-773`):** `updatePost` overwrites `b.c` instantaneously on every 32-sample grid boundary when automating `post_lc`, `post_hc`, `post_low`, or `post_high` → audible clicks/zipper pops on steep cuts.
  2. **Linear interpolation in pre-delay / ER tap line (`reverb.zig:878-886`):** `readPre` uses 2-point linear interpolation (`x0 + fr * (x1 - x0)`), dulling early reflections by up to −6 dB at Nyquist when `predelay` or `er_scale` sits on a half-sample and causing modulation aliasing during pre-delay automation.
  3. **Un-oversampled Thickness drive (`reverb.zig:948-950`):** `std.math.tanh(g * x) / g` runs at 1× base rate before the input allpasses, injecting aliased harmonics into the tank at `thickness > 0.7`.
  4. **Fixed 12 dB/oct post-cuts & 3-band Decay EQ:** `post_lc` / `post_hc` are locked to 2-pole Butterworth (`rbj(.hp2/.lp2)` at `reverb.zig:765-766`); real mixes often need 6/18/24 dB/oct slopes, and Decay-Rate EQ has only 1 bell (low shelf + 1 mid bell + high shelf) with no per-band audition/solo.
- **Visual & UX gaps:**
  1. **Hardcoded dark-blue palette (`reverb_ui.zig:33-50`):** `const col = struct { panel = rgb(24,32,45)... }` bypasses `v.tok` in `.studio` skin, so `Studio Light`, `Win 3.11`, `Editorial Swiss`, and `StyleOverride` tint/accent are ignored!
  2. **Incomplete `StyleOverride` knob support (`reverb_ui.zig:113`):** `drawKnob` only delegates `t.look.control.knob == .dial` to `drawDial`; `.wedge`, `.disc`, `.field`, and `.slider` overrides are ignored.
  3. **No visual Pre-Delay / ER feedback or Band Solo:** Dragging `post_lc`/`post_hc` handles (`reverb_ui.zig:346-352`) cannot adjust slope via scroll wheel (only `decay_mid` handles wheel for Q at `reverb_ui.zig:724`), and there is no click-hold band listen.

### 1.2 Delay (`src/dsp/delay.zig`, `src/ui/fx_ui.zig`, `src/ui/console_fx.zig:216-237`)
- **What's strong:** 4-point Hermite fractional taps (`delay.zig:103-118`), TPT SVF HP/LP in loop (`delay.zig:24-54`), raised-cosine 40 ms crossfade on time changes (click-free, `delay.zig:141-151`), bounded 110% feedback via `softClip` (`delay.zig:57-61`).
- **Sonic / DSP gaps:**
  1. **Single mono-linked time only (`delay.zig:15-21`, `core/fx.zig:115-136`):** No independent L/R times, stereo offset (`−50..+50 ms` or `%`), or Haas spread.
  2. **Mono-collapsing Ping-Pong (`delay.zig:157-159`):** `0.5 * (il + ir)` sums stereo inputs to mono before injecting into L only, destroying stereo synth/vocal width when ping-pong is engaged.
  3. **No analog/tape character:** Missing LFO wow/flutter modulation on read taps, missing Tape/BBD drive mode (current `softClip` is symmetric, un-oversampled, and only clips past ±1.0), and missing Repitch (tape-pitch-glide) delay-change mode alongside Fade.
  4. **Unsmoothed loop SVF coefficients (`delay.zig:127-134`):** `hp[c].set` / `lp[c].set` jump once per block (`l.len`) — block-size dependent AND zipper-prone when automating HP/LP!
  5. **No input Ducking or Freeze**, and linear dry/wet crossfade (`il + mx*(f - il)` at `delay.zig:165`) dips perceived loudness −3 dB at 50% mix on uncorrelated echoes.
- **Visual & UX gaps:**
  1. **Generic 8-bar table in Studio skin (`fx_ui.zig:160-198`):** No visual echo timeline, no ping-pong L/R lane preview, no filter curve; `console_fx.zig:216-237` only draws 16 static mono stems in framed skins.
  2. **Redundant Sync/Time UI:** `Division` and `Time (ms)` both sit permanently active even though one is ignored depending on `Sync`.

### 1.3 Compressor (`src/dsp/dyn.zig:32-180`, `src/ui/fx_ui.zig`, `src/ui/console_fx.zig:172-214`)
- **What's strong:** Textbook decoupled peak/RMS feed-forward topology (`dyn.zig:132-145`), continuous quadratic soft knee, upward expansion (`ratio < 1`), lookahead ring with PDC, external sidechain with cycle-safe topological sort + key PDC (`engine/fx.zig:515-649`).
- **Sonic / DSP gaps:**
  1. **No internal sidechain HPF/EQ:** Low-end kick energy pumps full-mix bus compression (`detect` reads raw `kl, kr` at `dyn.zig:132`).
  2. **Hard stereo-link only:** No `Stereo Link` (0–100%) or M/S detection mode.
  3. **Single-pole release only (`dyn.zig:143`):** Fast release distorts bass; slow release loses punch. Missing program-dependent Auto-Release (dual-stage fast transient + slow program envelope).
  4. **Unsmoothed `threshold`/`ratio`/`knee` (`dyn.zig:141`):** Only `makeup_db` and `mix` are smoothed (`dyn.zig:158-159`); fast threshold automation steps abruptly.
  5. **No Auto-Makeup gain.**
- **Visual & UX gaps:**
  1. **No transfer curve or GR history in Studio skin (`fx_ui.zig:125-140`):** Studio shows only a tiny 120×10 px bar in the header; the transfer curve & GR history in `console_fx.zig:172-214` only draw when `skin.framed(t)` is true!
  2. **Aliased UI-frame GR history:** `console_fx.History` (`console_fx.zig:17-51`) pushes one `gr_db` sample per UI frame (~60 Hz), dropping transient dips between frames.

### 1.4 Limiter (`src/dsp/dyn.zig:215-336`, `src/ui/fx_ui.zig`)
- **What's strong:** 48-tap 4× Hann-sinc true-peak detector (`dyn.zig:186-212`), O(1) monotonic sliding-minimum deque + boxcar averaging (`dyn.zig:299-316`) guaranteeing sample-peak brickwall compliance, exact PDC reporting (`lookahead + 6`).
- **Sonic / DSP gaps:**
  1. **Single-stage release pumps on mixed transients + sustained bass:** Needs dual-stage adaptive release (instant micro-release for short peaks, slower program release for sustained density).
  2. **No True-Peak overshoot safety clipper / ISP mode:** `dyn.zig:518` test confirms ideal 127-tap reconstruction can read slightly above ceiling on broadband noise; an optional 4× oversampled soft-clip/ISP stage guarantees ≤ ceiling dBTP even under ITU-R BS.1770-4.
  3. **Scalar `TruePeak.push` (`dyn.zig:199-212`):** 3×12 scalar MACs per channel per sample; trivially vectorizable with `@Vector(4, f32)` (4× speedup).
  4. **Reset pop on Lookahead edit (`dyn.zig:272-284`):** Changing `lookahead_ms` resets `env = 1` and `box = 1` instantly (mostly masked by graph recompile, but unsafe if edited live).
  5. **No Audition / Unity-Gain Listen (`Output − Input`)** for hearing limiting artifacts without loudness bias.
- **Visual & UX gaps:** Generic 4-bar list in Studio skin; no real-time scrolling GR waveform, no TP clip LED, no Ceiling/Input linked bar meter.

### 1.5 Multiband (`src/dsp/xover.zig`, `src/core/fx.zig:169-203`, `src/engine/fx.zig:453-469`)
- **What's strong:** Exact all-pass 3-band LR4 crossover (`Split3`, `xover.zig:13-35`) with `< 0.001 dB` magnitude deviation across 20 Hz–24 kHz, phase-coherent dry reference (`dl = sl[0]+sl[1]+sl[2]` at `xover.zig:94`) preventing parallel-mix comb filtering, zero latency.
- **Sonic / DSP gaps:**
  1. **Unsmoothed crossover frequencies (`xover.zig:65-69`):** `Split3.set` jumps SVF coefficients per block — audible clicks & instability spikes when sweeping `xlo` or `xhi`!
  2. **Hardcoded `knee_db = 6` and `.peak` detector (`engine/fx.zig:462`):** User cannot choose RMS or hard-knee per band.
  3. **No per-band Solo / Bypass / Mute**, no independent upward + downward compression (OTT-style dual-threshold per band), and no optional linear-phase crossover mode.
- **Visual & UX gaps:** 19 dense generic rows in `fx_ui.zig` with no interactive frequency-split display or per-band threshold/GR overlays in Studio skin; `console_fx.zig:109-111` draws 3 GR histories but no crossover spectrum or band labels.

### 1.6 Saturator (`src/dsp/sat.zig`, `src/core/fx.zig:139-151`, `src/ui/console_fx.zig:188-193`)
- **What's strong:** 129-tap Kaiser β=8 4× SIMD polyphase oversampler (`sat.zig:41-88`), fast Cephes `tanhV` (`sat.zig:108-122`), latency-matched dry delay (`latency = 32`), DC blocker for `.tube`.
- **Sonic / DSP gaps:**
  1. **Hard clip & Wavefolder alias at 4× (`sat.zig:291`):** Sharp discontinuities (`hard`) and rapid folds (`fold` at +24..36 dB drive) generate 1/k harmonics above 96 kHz that fold back; adding 1st-order ADAA (Antiderivative Antialiasing) inside the 4× loop pushes alias rejection > 80 dB at negligible CPU cost.
  2. **No Auto-Gain compensation:** Raising `Drive` from 0 → +24 dB blasts output level by +12..18 dB, forcing constant `Output` chasing.
  3. **No Pre/Post Tone (Tilt / Emphasis) or Bias control:** Real analog saturators shape harmonics via pre-emphasis/de-emphasis (tape/transformer warmth vs fuzz).
  4. **DC blocker only on `.tube` (`sat.zig:201`):** `.fold` on asymmetrical/DC-offset inputs can also produce sub-Hz DC offset.
- **Visual & UX gaps:**
  1. **Transfer curve bug in `console_fx.zig:188-193`:** Always plots `std.math.tanh` even when `Curve` is `.hard`, `.tube`, or `.fold`!
  2. Studio skin has only 4 plain parameter bars — no transfer curve, no harmonic/level meter.

### 1.7 Analysis Devices (`src/dsp/analysis.zig`, `src/ui/analysis_ui.zig`, `src/core/fx.zig:334-386`)
- **What's strong:** Lock-free 8192-sample stereo `Tap`, audio-thread BS.1770 loudness meter (never misses peaks even if UI is hidden), clean 5-device suite (`scope`, `correlation`, `spectrum`, `loudness`, `width`) respecting `skin.zig`.
- **Concrete bugs & gaps:**
  1. **Dead `Persistence` parameter (`core/fx.zig:345`, `analysis.zig:336-352`, `analysis_ui.zig:248-262`):** `scope_specs` exposes `Persistence (20..2000 ms)`, rendered as a draggable slider in `analysis_ui.zig`, but `analysis.paramsOf` never reads `fx[F.scope.persistence]` and `scope()` never applies it! Wire it to an exponential phosphor decay buffer or dot-history length.
  2. **`Spectrum` lacks Freeze / Peak Reset / Reference Overlay:** No button to freeze a snapshot or clear peak-hold; FFT is fixed at 4096 (85 ms resolution; adding 8192 option sharpens sub-bass < 60 Hz).
  3. **`Loudness` Reset UX:** Currently a `choice` (`Off`/`On`) that resets on any toggle change (`analysis.zig:43-47`); should be a momentary action button (`Reset`) plus clip-count indicator and EBU R128 / Streaming (−14 LUFS) target presets.

---

## 2. Wave 2 Deep Upgrade Designs

### 2.1 Echo / Delay v2 (`src/dsp/delay.zig` + bespoke `src/ui/delay_ui.zig`)

#### Backward-Compatible Param Table (`core.fx.delay`, indices 0..7 unchanged, 8..20 appended)
| # | Param | Range / Choices | Default | Notes |
|---|---|---|---|---|
| 0–7 | *(existing)* | `Sync`, `Division`, `Time`, `Feedback`, `Ping-pong`, `High-pass`, `Low-pass`, `Mix` | *(unchanged)* | Existing projects load identically (new params default inert) |
| 8 | `Mode` | `Stereo`, `Ping-Pong`, `Dual L/R`, `Mid/Side` | `Stereo` | Supersedes legacy `Ping-pong` toggle (if `pingpong==1` and `mode==0`, treat as `Ping-Pong`) |
| 9 | `R Division` | same `divisions` table | `1/8` (5) | Used in `Dual L/R` when `Sync` is on |
| 10 | `R Time` | `1..5000 ms` (log) | `250 ms` | Used in `Dual L/R` when `Sync` is off |
| 11 | `Offset` | `-50..+50 %` | `0 %` | Fine stereo L/R detune (shifts R tap relative to L, instant Haas width) |
| 12 | `Time Mode` | `Fade`, `Repitch`, `Jump` | `Fade` | `Fade` = existing 40 ms raised-cosine; `Repitch` = tape-inertia smoothed tap (`τ = 85 ms`); `Jump` = glitch/instant |
| 13 | `Drive` | `0..100 %` | `0 %` | Loop saturation: 0% clean softClip; >0% 2× OS asymmetric tape/BBD saturation + subtle 12 kHz HF rolloff |
| 14 | `Mod Rate` | `0.05..8 Hz` (log) | `0.6 Hz` | Dual quadrature sine + slow drift LFO (wow + flutter) |
| 15 | `Mod Depth` | `0..100 %` | `0 %` | `0..±4.5 ms` tap excursion (L/R 90° out of phase for lush stereo chorus tail) |
| 16 | `Ducking` | `0..30 dB` | `0 dB` | Automatic-threshold input envelope follower (reusing `reverb.zig:986-995` math) ducks wet output while dry sings |
| 17 | `Freeze` | `Off` / `On` (toggle) | `Off` | Mutes input injection, bypasses loop HP/LP/drive loss, locks feedback to `1.0 - 1e-7` |
| 18 | `Width` | `0..200 %` | `100 %` | Wet M/S width control |
| 19 | `Filter Q` | `0.5..4.0` (log) | `0.707` | Resonant dub-delay sweeps on loop HP/LP SVFs |
| 20 | `Mix Law` | `Equal Power`, `Linear` | `Equal Power` | Default `Equal Power` (`cos/sin`) for new instances; legacy defaults smoothly |

#### DSP Signal Flow & Key Fixes
1. **Per-sample smoothed SVF coefficients:** Smooth `log(hp_hz)`, `log(lp_hz)`, and `filter_q` on a 32-sample sub-grid (matching `reverb.zig:25`), making `Delay.process` **block-size independent** (`offline == realtime`) and click-free during dub filter sweeps.
2. **Width-preserving Ping-Pong:** Inject `(0.75*L + 0.25*R)` into L and cross-feed `L → R → L` (or `Input Width` cross-feed), keeping stereo imaging alive rather than collapsing to mono.
3. **2× Oversampled Tape/BBD Loop Saturator:** Lightweight 15-tap half-band FIR up/down inside the feedback return when `drive > 0.01`, applying asymmetric tape `tanh(g*x + 0.12*x*x) / g` + 8 Hz DC blocker. CPU cost: **~0.22% of one M3 Pro core** stereo at 48 kHz.
4. **Lock-free `DelayScope`:** Publish wet L/R RMS + duck gain (`gr[0..2]`) and current L/R tap times in ms for the bespoke UI.

#### Bespoke Echo-Tap UI (`src/ui/delay_ui.zig`, dispatched from `fx_ui.zig:84`)
```
┌────────────────────────────────────────────────────────────────────────────┐
│ [Stereo|Ping-Pong|Dual|M/S] [Fade|Repitch|Jump]   [Sync] [Freeze]  Duck -4 │
├────────────────────────────────────────────────────────────────────────────┤
│  ┌─ ECHO TIMELINE (L top lane / R bottom lane, 0..2 bars) ───────────────┐ │
│  │ L │  █       ▆       ▄       ▂     ·       (drag tap #1 X = Time,     │ │
│  │───┼───────────────────────────────────      drag tap #2 Y = Feedback) │ │
│  │ R │      █       ▆       ▄       ▂     ·   [HP ──╲______╱── LP curve] │ │
│  └───────────────────────────────────────────────────────────────────────┘ │
│  (Time L) (Time R/Off) (Feedback) (HP) (LP) (Drive) (Mod) (Duck) (Mix)     │
└────────────────────────────────────────────────────────────────────────────┘
```
- Uses `v.tok` & `skin.zig` (`skin.well`, `skin.dial`/`wg.drawBar`, `skin.curve`) so it adapts natively to Studio, Console, 3die, and every R36 Style Pack.
- Direct manipulation on the echo-tap graph: dragging the first echo horizontally edits `Time` (snapping to `Division` when `Sync` is on), dragging the decay envelope vertically edits `Feedback`, dragging the right-lane tap horizontally edits `Offset` / `R Time`, and dragging HP/LP vertical curtains sweeps the loop bandpass.

### 2.2 Reverb v2 Polish (`src/dsp/reverb.zig`, `src/ui/reverb_ui.zig`)
1. **Theme & StyleOverride compliance (`reverb_ui.zig`):** Replace hardcoded `col` struct (`reverb_ui.zig:33-50`) with token lookups (`v.tok.surface_panel`, `v.tok.surface_inset`, `v.tok.accent`, `v.tok.modulation`, `v.tok.text_primary`, `v.tok.text_dim`); route all rotary knobs through a unified `skin.knob(e, t, r, u, ...)` that honors all 6 `KnobStyle` variants.
2. **4-point Hermite `readPre` (`reverb.zig:878-886`):** Same 4-tap formula already used in the FDN loop (`reverb.zig:963-969`) — eliminates ER HF rolloff and pre-delay glide artifacts.
3. **Smoothed Post-EQ (`reverb.zig:759-773`):** Ramp `post` biquad coefficients linearly over 128 samples (or switch to TPT SVF for `post_lc`/`post_hc` with selectable 12 / 24 dB/oct slope).
4. **2× OS Thickness Drive + Decay-Trail Polish:** Run Thickness saturation through a lightweight 2× half-band oversampler; add an optional **4th Decay-EQ band** (Low-Mid bell, default 400 Hz) and **Alt+drag / click-hold Band Solo** (temporary bandpass audition on wet signal, Pro-R 2 workflow).

### 2.3 Dynamics & Saturator v2 Upgrades (`dyn.zig`, `xover.zig`, `sat.zig`, `fx_ui.zig`)
- **Compressor (`dyn.zig`):**
  - Append params `9: SC HPF (20..500 Hz, def 20 = off)`, `10: Stereo Link (0..100%, def 100%)`, `11: Auto Release (Off/On)`, `12: Auto Makeup (Off/On)`.
  - Dual-stage auto-release: fast follower (`τ_fast = release_ms * 0.25`) + slow follower (`τ_slow = release_ms * 2.5`) taking `min(g_fast, g_slow)` — dramatically cleaner on drum buses and vocals.
  - Smooth `threshold_db` & `ratio` with `a_sm` (5 ms).
  - Add lock-free 128-entry `GrRing` (`[128]std.atomic.Value(u32)` written every 256 samples = 5.3 ms) inside `FxBox` so **both** Studio and Console skins render a crisp, transient-accurate scrolling GR history + live interactive transfer curve (`fx_ui.zig` compact visualizer strip).
- **Limiter (`dyn.zig`):**
  - Vectorize `TruePeak.push` using `@Vector(4, f32)` over the 12 taps (4× fewer instructions).
  - Append params `4: Style (Transparent / Punch / Aggressive)`, `5: True Peak ISP (Off/On, def On)`, `6: Audition Unity (Off/On)`.
  - Add dual-stage release + optional 4× OS ceiling guard clipper so ITU-R BS.1770-4 true peak never exceeds `ceiling_db` by more than +0.02 dBTP.
- **Multiband (`xover.zig`):**
  - Smooth `log(xlo)` and `log(xhi)` per 32-sample sub-grid (eliminates crossover sweep clicks).
  - Append per-band `Solo` / `Bypass` toggles (`19..24`) and global `Detector (Peak/RMS)` (`25`).
  - Add interactive 3-band crossover & GR visualizer strip above/beside the band controls (draggable vertical crossover lines + per-band threshold handles).
- **Saturator (`sat.zig`):**
  - Add 1st-order ADAA inside the 4× oversampled loop for `.hard` ($F_1(x) = \tfrac{1}{2}x^2$ for $|x|\le 1$, $|x| - \tfrac{1}{2}$ for $|x|>1$) and `.fold` ($F_1(x) = -\tfrac{2}{\pi}\cos(\tfrac{\pi}{2}x)$) — reduces residual aliasing by **+20–28 dB** at ~5 ops/sample.
  - Append params `4: Tone (-100..+100% pre/post tilt)`, `5: Bias (-50..+50% asymmetry)`, `6: Auto Gain (Off/On, def On for new instances)`.
  - Run the 8 Hz DC blocker on **all** curves whenever `bias != 0` or `curve ∈ {.tube, .fold}`.
  - Fix `console_fx.zig:188-193` to call `dsp.sat.shape(curve, ...)` (or exact mirror formula) so all 4 curves draw accurately, and expose the live transfer curve in Studio skin too.

### 2.4 Automated Offline Sonic Test Harness (`src/dsp/sonic_test.zig`)

A deterministic `zig build test-sonic` suite extending `src/dsp/fx_bench.zig` that renders **4 standardized synthetic stimuli** at 48 kHz (stereo, 2–4 s each) through every FX device and checks quantitative acoustic invariants:

| Stimulus | Synthesis Formula (deterministic PRNG seed) | Primary Tests |
|---|---|---|
| **1. Drum Transient** | 55 Hz exponential pitch-drop kick (160→55 Hz over 25 ms) + 8 kHz band-limited snare crack (2 ms attack, 60 ms decay) at 120 BPM | Limiter brickwall (`peak ≤ ceil`, `dBTP ≤ ceil + 0.05`), Compressor attack/punch preservation, Delay tap timing, Gate/Transient Shaper |
| **2. Vocal Formant** | `tune_singer.synth(&phrase, .{ .seed = 11 })` (male & female vowels, vibrato, breath, sibilants) | Reverb clarity & ducking depth, De-Esser sibilant reduction vs vowel transparency, Tune formant preservation |
| **3. Saw Chord** | 5-voice band-limited PolyBLEP sawtooth triad + bass (C2, G2, E3, B3, D4, −12 dBFS) | Saturator THD & harmonic-to-alias rejection (≥ 65 dB below 20 kHz), Chorus/Phaser mono fold-down, Auto-Filter resonance stability |
| **4. Impulse & Log Sweep** | Unit impulse (sample 1024) + 20 Hz→20 kHz log sine sweep (2 s) + 4986 Hz alias probe | Exact PDC latency (±0 samples), Multiband flat-sum `< 0.002 dB`, Reverb per-octave RT60 accuracy (±8%), block-size invariance (`1 / 97 / 512` bit-identical), mono fold-down cancellation check (`corr ≥ 0.2`), and **automation click check** (ramp every automatable param full-scale over 500 ms and assert `max |y[n] - y[n-1]|` stays within band-limited bound) |

---

## 3. Blueprint for Wave 3 Missing Default DAW Devices

All new audio FX register cleanly in 4 places: `core.project.DeviceKind`, `core.fx.Kind` + `specs()`, `engine.fx.State` + `FxBox.create/processAt/latencyOfArmed`, and `ui/fx_ui.zig` (`kindName` + optional bespoke UI). MIDI FX run in `src/engine/midi.zig` before `processInst`.

### Priority 1 — `Utility` (`src/dsp/utility.zig`)
- **Params (10):** `Gain (-inf..+35 dB, def 0)`, `Pan (-100..+100%, law: -3 dB / stereo balance)`, `Width (0..400%, def 100%)`, `Mono (Off/On)`, `Bass Mono (Off/On)`, `Bass Freq (50..500 Hz, def 120 Hz)`, `Bass Audition (Off/On)`, `Phase L (Off/On)`, `Phase R (Off/On)`, `Channel Mode (Stereo / Swap / Left / Right)`, `DC Filter (Off/On)`, `Mute (Off/On)`.
- **DSP:** 5 ms smoothed linear gain/pan/width; 2-pole LR4/SVF split for `Bass Mono` (mono-sums `< Bass Freq` while keeping highs untouched, phase-compensated via allpass on highs — reusing `xover.zig`'s exact TPT SVF!); 1-pole 5 Hz DC blocker. **Latency: 0 smp. CPU: < 0.05% core.**
- **UI:** Compact 1-column strip with Gain knob, Pan/Width bars, Bass Mono crossover readout, and Phase ØL / ØR / Swap / Mute toggle buttons.

### Priority 2 — `Modulation Suite: Chorus / Flanger / Phaser` (`src/dsp/modfx.zig`)
- **Params (12):** `Mode (Chorus / Flanger / Phaser)`, `Rate (0.05..10 Hz, log, or Tempo Sync)`, `Sync (Off/On)`, `Division`, `Depth (0..100%)`, `Feedback (-95..+95%)`, `Delay / Center (0.3..30 ms or 80..6000 Hz)`, `Voices / Stages (2/3/4 voices or 4/6/8/12 stages)`, `Stereo Phase (0..180°)`, `Warmth (0..100%)`, `HPF (20..1000 Hz)`, `Mix (0..100%)`.
- **DSP:**
  - *Chorus:* 3-voice quadrature-LFO fractional Hermite delay lines (7–25 ms) with BBD HF rolloff + soft feedback.
  - *Flanger:* Through-zero capable short delay (0.2–10 ms; adds fixed 2 ms dry delay only in TZ mode, or standard 0-latency flanger) with bipolar feedback (`+` jet / `-` hollow).
  - *Phaser:* Cascade of 4–12 1st-order ZDF allpass sections (`y = (g*x + s)/(1+g)`) with L/R phase-offset LFO, bipolar feedback, and soft tanh warmth.
- **Latency: 0 smp (standard). CPU: ~0.18% core.**
- **UI:** Mode tabs + live animated LFO/phase-notch visualizer + 6 rotary knobs.

### Priority 3 — `Auto-Filter` (`src/dsp/autofilter.zig`)
- **Params (15):** `Topology (SVF 12 / SVF 24 / Ladder 24)`, `Type (LP / HP / BP / Notch / Morph)`, `Cutoff (20..20k Hz, log)`, `Resonance (0..100%)`, `Drive (0..24 dB)`, `Env Amount (-100..+100%)`, `Env Attack (0.5..200 ms)`, `Env Release (5..1000 ms)`, `LFO Shape (Sine/Tri/Saw/Sq/S&H)`, `LFO Rate / Sync`, `LFO Amount (0..100%)`, `LFO Stereo Phase (0..180°)`,`Sidechain Key` (reuses existing `Device.sidechain`!), `Output`, `Mix`.
- **DSP:** Zero-delay-feedback 4-pole nonlinear Moog ladder (Huovilainen/Zavalishin tanh-saturated stages, 2× oversampled for self-oscillation stability) + 2-pole/4-pole TPT SVF; per-sample smoothed log-cutoff modulation `fc * 2^(env_oct + lfo_oct)`. **Latency: 0 smp (SVF) / 16 smp (2× Ladder). CPU: ~0.25% core.**
- **UI:** Interactive XY filter response graph (drag cutoff × resonance, live moving cutoff ghost showing Env+LFO modulation).

### Priority 4 — `De-Esser` (`src/dsp/deesser.zig`) & `Gate / Transient Shaper` (`src/dsp/gate_trans.zig`)
- **De-Esser:**
  - *Params (8):* `Mode (Split-Band / Wideband)`, `Freq (2000..16000 Hz, log)`, `Bandwidth / Q (0.5..4)`, `Threshold (-60..0 dB)`, `Range (-24..0 dB)`, `Attack (0.1..10 ms)`, `Release (10..200 ms)`, `Listen (Off/On — auditions sibilant sidechain)`.
  - *DSP:* Bandpass sidechain detector driving either dynamic high-shelf/bell cut (Split-Band, zero phase smear outside sibilants) or broadband gain reduction (Wideband), with 2 ms lookahead optional. **CPU: ~0.12% core.**
- **Gate / Transient Shaper:**
  - *Params (11):* `Mode (Gate / Transient / Both)`, `Gate Thresh (-80..0 dB)`, `Hysteresis (0..12 dB)`, `Floor (-80..0 dB)`, `Attack / Hold / Release`, `Sidechain HPF`, `Trans Attack (-100..+100%)`, `Trans Sustain (-100..+100%)`, `Mix`.
  - *DSP:* Hysteresis gate (open above `T`, close below `T − H`, smooth gain floor) + SPL-style differential envelope transient shaper (`Δ_atk = env_fast(1ms) - env_med(15ms)`, `Δ_sus = env_med(15ms) - env_slow(120ms)`). **Latency: 0 smp. CPU: ~0.10% core.**

### Priority 5 — `Bitcrusher / Lo-Fi` (`src/dsp/lofi.zig`) & `Shimmer / Convolution` (extending `reverb.zig`)
- **Bitcrusher / Lo-Fi:**
  - *Params (10):* `Bit Depth (1..24 bits, continuous)`, `Downsample (1..64×, log)`, `Jitter (0..100%)`, `Dither (Off / TPDF)`, `Pre-Filter (Off/On)`, `Post-LP (500..20k Hz)`, `Wow/Flutter (0..100%)`, `Noise (0..100%, vinyl/tape)`, `Drive`, `Mix`.
  - *DSP:* Fractional sample-and-hold with optional clock jitter, mid-tread quantizer `round(x * Q)/Q` with TPDF dither, TPT SVF reconstruction filter, subtle modulated delay wow/flutter. **Latency: 0 smp. CPU: ~0.08% core.**
- **Shimmer & Convolution (Reverb Style extensions `Style.shimmer` / `Style.convolution`):**
  - *Shimmer:* Dual-grain pitch shifter (+12 st / +7 st / −12 st, 40 ms crossfaded Hann grains) inserted inside the FDN feedback loop with `Shimmer Mix (0..100%)` and `Shimmer Pitch`.
  - *Convolution:* Uniformly partitioned overlap-save FFT convolver (block size 256/512, zero latency via direct-path first partition) loading user `.wav` IRs from `MediaStore` (up to 6 s stereo true-stereo/mono IR), running through the existing Reverb `post-EQ`, `predelay`, `width`, and `ducking` stages! **CPU: ~0.4% core for 3 s stereo IR.**

### Priority 6 — MIDI FX (`src/engine/midi.zig`, `core.project.DeviceKind`)
Extend the `live_pitch` / `live_note_length` MIDI-effect pipeline (`src/core/fx.zig:767-796`, `src/engine/midi.zig`) with 3 first-class native MIDI FX (`isMidiFx(kind)`):
1. **`Arpeggiator`:** `Style (Up / Down / Up-Down / Random / Order / Chord)`, `Rate (1/4..1/32T)`, `Gate (10..200%)`, `Octaves (1..4)`, `Swing (-50..+50%)`, `Hold/Latch`, `Velocity Mode (As Played / Accent / Ramp)`. Evaluated sample-accurately during `compileNotes` and realtime live-MIDI pass-through.
2. **`Chord`:** Up to 6 semitone offsets (`Shift 1..6`, `-24..+24 st`), per-voice velocity scaling (`Vel 1..6`), and `Strum (0..80 ms)` micro-delay.
3. **`Scale Lock`:** `Root (C..B)`, `Scale` (reusing `core.fx.scale_names`), `Mode (Snap Nearest / Fold Up / Fold Down / Filter Drop)`, `Transpose (-24..+24 st)`.
- **Data/Engine note:** MIDI FX sit before index 0 (`instrument`) in `Track.devices` and transform the `[]NoteEvent` buffer fed into `processInst` / plugin instruments, with 0 audio latency and deterministic offline == realtime rendering.
