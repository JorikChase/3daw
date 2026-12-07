# Reverb — the native flagship reverb (D61)

Status: DSP, device and panel green and committed on `claude/reverb-96049d`.

D61 makes the native reverb a flagship tool modelled closely on FabFilter Pro-R 2, including a
close visual match (it replaces D6 for this tool; revisit before any public release). This page
is the research, the design, and the measurements.

## 1. What Pro-R 2 offers (research)

Sources: FabFilter's Pro-R 2 help
([main controls](https://www.fabfilter.com/help/pro-r/using/maincontrols),
[decay rate EQ](https://www.fabfilter.com/help/pro-r/using/decayrateEQ),
[post EQ](https://www.fabfilter.com/help/pro-r/using/postEQ),
[spectrum analyzer](https://www.fabfilter.com/help/pro-r/using/spectrumanalyzer),
[what's new](https://www.fabfilter.com/help/pro-r/intro/fabfilterpror),
[overview](https://www.fabfilter.com/help/pro-r/using/overview)), the
[product page](https://www.fabfilter.com/products/pro-r-2-reverb-plug-in), the
[Pro-R 1 manual](https://www.fabfilter.com/help/ffpror-manual.pdf), reviews in
[Sound on Sound](https://www.soundonsound.com/reviews/fabfilter-pro-r),
[Bedroom Producers Blog](https://bedroomproducersblog.com/2017/02/27/fabfilter-pro-r-review/),
[MusicRadar](https://musicradar.com/news/fabfilter-pro-r-2-reverb-plugin),
[Tape Op](https://tapeop.com/reviews/gear/159/pro-r-2-reverb-plug-in) and
[Production Expert](https://www.production-expert.com/production-expert-1/new-features-fabfilter-pro-r-2-first-look).
Full notes with a URL per claim: [research/reverb-pro-r2.md](research/reverb-pro-r2.md).

| Control | Pro-R 2 | Ours |
|---|---|---|
| **Space** | one stepless knob, ~200 ms … ~10 s; blends >12 room models (size + decay together); shows the decay time | 0.2 … 10 s; blends five room anchors (ambience → room → chamber → hall → cathedral) by log decay time: size, natural HF/LF absorption, ER pattern, diffusion |
| **Decay Rate** | 25 … 400 % of the Space decay, room unchanged | same |
| **Style** | Modern / Vintage / Plate | same: Modern = natural; Vintage = darker, lower bandwidth (9 kHz), more movement, fewer ERs; Plate = no ERs, small dense tank, bright |
| **Predelay** | 0 … 500 ms; sync Off/¼/⅛/1⁄16/1⁄32 with a 50–200 % offset | same |
| **Character** | 0 % clean/static → 50 % lively (modulation, stronger ERs) → 100 % chorus | same: per-line modulation depth and rate, ER level |
| **Thickness** | density + saturation at the input | input diffusion amount + a soft saturation above 50 % |
| **Distance** | close = bright, strong ERs; far = slower build-up, diffuse | ER level, ER brightness (16 → 3.5 kHz), ER spread, late onset delay, extra diffusion |
| **Brightness** | HF absorption / balance | bipolar: scales the room's natural HF decay ratio (¼× … natural … flat) + a ±3 dB tilt at the output (so it still acts during Freeze, like Pro-R) |
| **Stereo Width** | 0 % mono, 50 % full cross-feed, 100 % independent L/R, >100 % side boost | same semantics (input cross-feed, then side gain) |
| **Ducking** | input-triggered, depth only, automatic threshold | depth 0 … 30 dB, threshold automatic (−20 dB under the recent input peak, floor −60 dBFS) |
| **Auto Gate** | on/off + hold, automatic threshold | same (hold 10 … 2000 ms) |
| **Freeze** | endless decay, input ignored; Distance/Thickness stop | same (lossless tank, input muted; the lines stop moving so nothing is lost) |
| **Mix** (+ Lock) | dry/wet | equal-power dry/wet + **Wet Only** (for returns: on by default on return tracks) |
| **Decay Rate EQ** | up to 6 bands (bell, shelves, notch) in % of the decay; blue curve, blue % scale left | 3 bands (low shelf, bell with Q, high shelf), 12 % … 400 %, blue curve + scale |
| **Post EQ** | up to 6 bands incl. 96 dB/oct cuts, per-band M/S; yellow curve, yellow dB scale right | low cut, high cut, low shelf (250 Hz), high shelf (4 kHz) |
| **Display** | thin white live output spectrum; soft yellow "decay trails" falling at each frequency's decay rate | same idea (D36: live data, not animation): white spectrum of the wet output, decay trails from the measured spectrum decaying at T60(f) |

Pro-R 2 has **no early-reflection level knob** — ERs follow Distance and Character — and no
auto-gain. We follow that. Decay-rate units are percent of the main decay, as in Pro-R.

## 2. Algorithm (literature → design)

- **FDN** (Jot & Chaigne 1991, AES preprint 3030; Smith,
  [PASP FDN chapter](https://ccrma.stanford.edu/~jos/pasp/FDN_Reverberation.html)): 16 delay
  lines, orthogonal feedback, one absorption filter per line with
  |Hᵢ(f)| = 10^(−3·dᵢ / (fs·T60(f))), so every mode decays at T60(f) regardless of line length.
- **Feedback matrix**: 16×16 Hadamard as a fast Walsh–Hadamard transform (64 adds, no
  multiplies, maximally dense; [PASP](https://ccrma.stanford.edu/~jos/pasp/Hadamard_Matrix.html)).
  Householder at N = 16 tends towards parallel combs.
- **Accurate decay per frequency**: each line's absorption = broadband gain × a 19-band
  half-octave graphic EQ (low shelf 31 Hz, 17 bells 44 Hz … 11.3 kHz with Q 1.9, high shelf
  16 kHz). Band gains come from the interaction-matrix least squares of Välimäki & Liski 2017
  ("Accurate cascade graphic equalizer", IEEE SPL), weighted for relative T60 error as in
  Schlecht & Habets 2017 (DAFx, "Accurate reverberation time control in FDNs"), then refined
  up to three times against the true filter responses. The baseline gain is the least
  attenuated point so the bands only cut (no boost ripple where the target is a fraction of a
  dB). Filters run in f64 (f32 coefficients cannot hold a 0.1 dB low-shelf gain accurately).
  Prawda, Välimäki & Schlecht (DAFx 2019) and the two-stage filter of Välimäki, Prawda &
  Schlecht 2024 ([arXiv](https://arxiv.org/abs/2403.20090)) are the path to third-octave
  accuracy later.
- **Modulation** (Dattorro 1997 "Effect Design Part 1", JAES 45(9); Schlecht & Habets 2015
  time-varying FDNs): every line's read point moves with its own slow sine (0.1 … 1.9 Hz,
  depth up to 1.2 ms × Character^1.6). The read is 4-point Hermite; its HF loss — static when
  the length is fractional, averaged over the modulation otherwise — is subtracted from what the
  absorption filter applies, so Character does not shorten the HF decay. Settled lines are an
  integer number of samples long (no loss at all on a clean tail).
- **Early reflections** (Moorer 1979, [PDF](https://freeverb3-vst.sourceforge.io/doc/aboutThisReverberationBusiness.pdf)):
  a 12-tap stereo tapped line read from the pre-delay buffer, spread by room size and the room
  anchor, pulled together and darkened by Distance.
- **Input**: 8 Hz DC blocker, Width cross-feed, pre-delay, Thickness saturation, 4 Schroeder
  allpass diffusers per channel, injected into even (L) / odd (R) lines with a Hadamard sign row.
- **Output**: late L/R = two orthogonal Hadamard rows over the lines (decorrelated), plus ERs;
  width as side gain; tone chain (10 Hz floor high-pass, post-EQ, Brightness tilt, Vintage
  bandwidth); ducking and auto gate from the dry envelope; output gain; equal-power mix.
- **Level**: late-field gain ∝ T^−¼ (energy ∝ √T): long spaces are a little louder, never a
  wall. Wet IR energy stays within +3 … −2 dB of the impulse from 0.2 s to 10 s.
- **Realtime**: everything allocated in `init`; `process` never allocates or locks. Parameters
  apply on a 32-sample grid counted from `init`; filter redesigns happen at most every 256
  samples; LFO renormalisation is on the grid. So the output is a function of the per-sample
  input and parameters only: block size does not change a bit (tested), offline == realtime.
- **Testing method**: Schroeder 1965 backward integration, T20 (−5 … −25 dB, ISO 3382-1) per
  third-octave band at octave centres, on the late field (after 120 ms). L/R normalised
  correlation and mono fold-down (L+R energy vs L/R) for mono compatibility.

## 3. Measured (`src/dsp/reverb_test.zig`, 48 kHz)

| what | result |
|---|---|
| RT60 per octave 125 Hz … 8 kHz vs target, measured from the IR | default (1.8 s, clean): ≤ 1.9 %; decay EQ (lows 160 %, mid dip 75 %, highs 60 %): ≤ 9.0 % (8 kHz; ≤ 5 % elsewhere); small bright room 0.5 s: ≤ 3.1 %; Character 50 % (modulated): ≤ 4.0 %; Plate 3 s: ≤ 4.2 % |
| absorption filters vs target, per line, 40 Hz … 16 kHz in ⅙ octaves (as T60 error) | default 3.1 %; steep decay EQ 6.4 %; 0.3 s dark 6.4 %; 8 s with lows ×4 and highs ×0.12: 7.1 % |
| extremes (10 s × 400 %, every EQ at its limit, Character 100 %, Thickness 100 %, width 200 %, post-EQ +18 dB; and 0.2 s × 25 %) | finite, bounded (peak ≤ 6.6 on full-scale noise), energy never grows after the input stops |
| DC | 0.5 DC in for 5 s → 7·10⁻⁶ mean wet out |
| Freeze | holds to 0.0 dB over 7 s with input still arriving (ignored); after release a 1 s decay is −128 dB in 2 s |
| mono compatibility (2 s hall, Character 25 %) | L/R correlation 0.02; mono fold-down +0.09 dB; worst octave −0.30 dB; Width 0 = exactly mono |
| block-size independence | 512 vs 37-sample blocks: bit-identical (modulated, pre-delay, ducking, gate on) |
| CPU per stereo instance, ReleaseFast, Apple Silicon | **1.2 % of one core** at 48 kHz; a decay redesign (when Space/Decay/Brightness/decay EQ move) costs 143 µs, at most every 256 samples (≤ 2.7 % while those are automated continuously) |

## 4. Device

`DeviceKind.reverb`, params in `core.fx.reverb` (29 params, `set_fx_param` addressable;
automation and modulation target the same indices, D51/D52; MCP `fx_set_param` lists them).
⌘K: **Reverb**. On a return track the device is added with **Wet Only** on and Mix 100 %.
Latency 0. The engine box (`engine/fx.zig`) meters wet level / ducking / gate (dB) and exposes
a lock-free scope of input + wet for the panel.

## 5. Panel (`src/ui/reverb_ui.zig`, D61 close visual match)

![Reverb panel](m5/shots/04-reverb.png)

- Knob strip: Style (Modern / Vintage / Plate) · Decay Rate · Character · Thickness · Distance ·
  **Space** (big, centre, decay time in yellow; "2.40 s × 150 %" when Decay Rate ≠ 100 %) ·
  Brightness · Stereo Width · Ducking · Predelay (+ Sync chip; synced → Offset knob) · Mix ·
  Freeze / Auto Gate / Wet Only. Knobs drag vertically (Shift = fine), wheel nudges,
  double-click resets; they light up on hover and press (D57).
- Display: blue decay-rate EQ curve and % scale (left), thin blue effective decay (room +
  Brightness + EQ), yellow post-EQ curve and dB scale (right), white live wet spectrum, soft
  yellow decay trails falling at each frequency's T60 (aged by the audio clock: data, D36).
  Blue handles = decay low shelf / mid bell (wheel = Q) / high shelf; yellow = post low cut,
  high cut, low shelf, high shelf. Double-click a handle resets its band.
- Bottom bar: T60 at 1 kHz, wet / duck / gate readouts, Gate Hold, Decay Mid Q, Output.
- On the default (short) rack height the strip is compact (values show on hover); drag the
  panel divider up for full Pro-R proportions (`docs/m5/shots/03-reverb-compact.png`).
- MCP tree ids: `device_panel.device.<id>.knob.<space|decay_rate|character|thickness|distance|
  brightness|width|ducking|predelay|predelay_offset|mix>`, `.display`, `.handle.<decay_low|
  decay_mid|decay_high|post_low_cut|post_high_cut|post_low_shelf|post_high_shelf>`,
  `.style.<0|1|2>`, `.freeze`, `.gate`, `.wet_only`, `.predelay_sync`, `.wet_meter`.

## 6. Try it

1. `+ Return` (or ⌘K → add a return track), select it, ⌘K → **Reverb**: it comes up Wet Only,
   Mix 100 %.
2. On a vocal / drum track, turn its send to that return up.
3. Play: turn **Space** for the room and length, **Distance** for how far back, **Character**
   for movement; pull the blue high handle down for a darker tail, the yellow low-cut handle
   right to keep the lows clean. **Freeze** holds the tail, **Ducking** keeps it under the voice.
Over MCP: `device_add {track, kind:"reverb"}`, `fx_set_param {device, param, value}`.

## 7. Gaps (next)

- Decay EQ has 3 fixed bands (Pro-R: up to 6 free bands incl. notch); post-EQ is 4 fixed
  stages (Pro-R: 6 free bands, 96 dB/oct, per-band M/S).
- No IR import, no surround/Atmos, no piano strip, no MIDI learn of our own (automation covers it).
- Above ~12 kHz a heavily modulated tail (Character > 60 %) decays a little faster than drawn:
  the Hermite read loss there exceeds what the loop may give back.
- Steep decay curves (2× per octave) are realised to ~7 %; third-octave absorption (31 bands)
  or the two-stage filter would bring that to ~1 %.
- Space blends five anchors, not twelve rooms; room icons around the Space knob not drawn.
- Freeze stops the chorus (Pro-R keeps Character moving in Freeze) so the tank is exactly lossless.
- The live spectrum and trails are verified headless (sine and decay tests) and in the panel
  test with injected data; the app screenshots were taken without an audio device, so they show
  the curves without a spectrum.
- 2-D handle drags are two coalesced edits (x and y params): undo takes two steps.
- Panel colours are constants in `reverb_ui.zig`, not yet theme tokens (D29/D59).
- `zig build test-*` reports "failed command" for several modules on this machine even when
  every test passes (the test binaries run directly report all passed, exit 0) — pre-existing,
  not reverb-specific.

## 8. Assumptions (Jorik unavailable; decided in the spirit of D61)

- A1r: Pro-R 2 defaults are unpublished; ours: Space 1.8 s, Decay Rate 100 %, Character 25 %,
  Thickness 50 %, Distance 30 %, Brightness 0, Width 100 %, Mix 25 % (100 % + Wet Only on returns).
- A2r: Space blends 5 room anchors (Pro-R: >12 unnamed models).
- A3r: Decay-rate EQ = 3 fixed bands (low shelf, bell + Q, high shelf), range 12 … 400 %;
  post-EQ = low/high cut (12 dB/oct) + 250 Hz / 4 kHz shelves ±18 dB. Fits the 32-param device
  slot without changing `core.fx.max_params` (shared with the parallel EQ v2 work).
- A4r: Ducking/Auto Gate threshold is automatic (−20 dB under the recent input peak).
- A5r: Brightness is bipolar (−100 … +100 %).
- A6r: Freeze stops the modulation so the tank is exactly lossless.
- A7r: Wet Only is our explicit toggle for sends (Pro-R has Lock Mix instead).
- A8r: Pro-R colour/layout matched from FabFilter's documented colours (blue decay, yellow post,
  white spectrum, yellow trails) and review descriptions; no FabFilter artwork or logo is used.

