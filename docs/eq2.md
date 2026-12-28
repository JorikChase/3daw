# EQ v2 — the flagship EQ (D61)

Decisions: **D61** (native EQ modelled closely on FabFilter Pro-Q 3 and Kirchhoff-EQ, including a
close visual match; replaces D6 for the EQ), D16, D36 (no UI animation; live analyzer data is
fine), D45 (zero-latency mode), D51–D57 (ParamAddr, ZON panels, own layout kit, reactive states),
D58–D60. Research: R15 (`docs/research/R15-eq-dynamics.md` on `claude/r15-eq-dynamics-50e86d`).

Kirchhoff's principle, as we read it: **a digital EQ should behave like the analog filter it names,
all the way to Nyquist** (no cramping, honest phase options). Pro-Q 3's principle: **every tool is
one gesture away on one big curve**.

## 1. Model (`src/core/project.zig`, `// ---- EQ v2`)

| item | v1 (M1–M5) | v2 |
|---|---|---|
| bands | 8 | **24** fixed slots (`eq_bands`); a band keeps its slot so ParamAddr automation stays put |
| shapes | bell, low/high shelf, low/high cut, notch | + **band pass, tilt shelf, flat tilt** |
| cut slope | 6–96 dB/oct | same; Q > 0.707 adds resonance to the steepest section |
| per band | on, kind, freq, gain, q, slope | + **bypass**, **place** (stereo/L/R/M/S), **dyn** (threshold, range ±30, attack, release, external key) |
| device | — | `EqConfig`: **phase** (zero latency / natural / linear + quality), **auto gain**, **output gain/pan**, gain scale, analyzer settings (pre/post, range, speed, tilt), **collision track**, display range, panel width |
| commands | `set_eq_band` | + `set_eq_config`; `set_sidechain` now also keys an EQ |

Migration: project files and collab docs carry bands by index, and every new field has a default,
so an 8-band project loads into bands 0–7 with bands 8–23 empty and `EqConfig` at defaults
(zero latency, same sound as before except the matched design — see §2). `.als` import still maps
EQ Eight's 8 bands to 0–7.

## 2. DSP (`src/dsp/eq.zig`, `eq_lin.zig`, `analyzer.zig`)

Every band is first an **analog prototype** (sections in s normalised to the band frequency). The
three phase modes derive their filters from it:

- **Zero latency** (default, D45): matched IIR. Poles by the matched-z transform (impulse invariance
  of the analog poles); numerator by matching the analog magnitude exactly at DC and Nyquist and
  least-squares over a 24-point log grid (Vicanek 2016, with LS in place of his third point). A cut
  bell/shelf is the exact inverse of its boost twin, so the twin whose poles sit lower is designed
  and inverted when needed. No bilinear warping → **no cramping**.
- **Natural phase**: the same matched design at 4× the rate between linear-phase resampling FIRs
  (193 taps, Kaiser β 8). Magnitude and phase follow the analog prototype through 20 kHz; latency
  48 samples.
- **Linear phase**: FIR from the analog magnitude (frequency sampling, Kaiser β 6), 4096/8192/16384
  taps at 48 kHz (doubled at 88.2/96 k), uniform-partitioned overlap-save convolution (partition
  256). Latency = taps/2 + 256 per stage; bands on M/S get a second stage (latency doubles, as in
  Pro-Q). Kernels are designed on the control thread, refcounted by graphs, copied by the audio
  thread at a partition boundary and crossfaded over one partition.

Dynamic bands (bell, shelves, tilts): band-shaped detector (band pass at the band, low/high pass
for shelves, wideband for tilts) on the EQ input or the external key; peak envelope with
attack/release; gain moves 1:1 over a 6 dB soft knee toward `gain + range`; coefficients
re-derived every 32 samples counted from the engine start (offline == realtime). In linear phase
the dynamic bands run as matched IIR after the FIR (their key is delayed to match).

Solo: the input through a filter that keeps what the band acts on (band pass; low/high pass for
shelves and cuts — a cut solos what it removes). Auto gain: pink-noise power through the static
curve at 31 third-octave points, compensated at the output.

## 3. Engine (`src/engine/eq2.zig`)

`EqBox` per device id, pooled like `FxBox` (heap; survives graph swaps). It replaces the inline
`EqSlot`s (renderer state shrank, and the 4-EQs-per-track limit is now 32). Glide/crossfade
semantics from M2 are unchanged. External keys reuse the compressor's sidechain taps, ordering and
PDC (`fx.orderSidechains`, `fx.chainLatency`). Latency counts in PDC like plugin latency.

## 4. Analyzer data path

Audio thread → UI, lock-free: each box owns three single-producer rings (pre, post, other track).
The writer stores samples, then release-stores a running count; it only writes while a reader
called `keepAlive` within the last second. The reader copies the newest 8192 samples and drops a
torn copy (seqlock check). FFT, log binning (up to 512 columns, 10 Hz–30 kHz), ballistics (instant
rise, 6–96 dB/s fall), tilt, peak hold and freeze run on the reader's thread (`dsp.analyzer`).
Collision: the chosen track's post-chain signal goes into the box's `other` ring (renderer tap);
overlap = both within 40 dB of the top and within 18 dB of each other.

## 5. UI (`src/ui/eq_ui.zig`)

Close visual match to Pro-Q 3 (D61): a large dark display, spectrum filled behind the curve, the
summed curve bright on top, each band's own curve tinted in the band colour, round band nodes in
per-band colours, a floating band panel next to the selected node, piano strip and frequency labels
on the bottom axis, dB scale at the right, output meter at the far right, bottom bar with phase
mode, analyzer and output controls. Interaction: drag = freq/gain, wheel = Q (slope on cuts),
Alt-hold = solo, double-click empty = add (shape by position: shelves/cuts at the edges),
double-click node = remove, right-click = band menu (shape, slope, stereo placement, dynamic).
Reactive hover/pressed per D57; every node and control has an MCP tree id `eq.<dev>.<part>`.
No animation (D36); the analyzer is live data.

## 6. MCP

`eq_set_band` (partial), `eq_add_band`, `eq_remove_band`, `eq_set_config`, `eq_solo`,
`eq_analyzer` (pre/post/other/collision columns as data, plus the curve and dynamic gains).

## 7. Tests

DSP: analog formulas (defining gains, flat tilt line), matched vs analog error over 20 Hz–20 kHz
at 44.1/48/96 kHz, the cramping case vs RBJ, notch null, natural phase magnitude+phase+latency,
linear phase symmetry+magnitude+latency, dynamic bands (static, compress, expand, external key),
block-size independence, stability. Engine: glide/crossfade click test, offline == realtime,
key PDC. Core/collab: v2 commands, migration of 8-band files, collab fuzz with v2 fields.

## 8. Measurements (2026-12-07, M-series Mac)

| what | result |
|---|---|
| matched vs analog, bell/shelf/tilt, f0 ≤ 10 kHz, Q 0.3–8 (shelves ≤ 2), ±6/18 dB, fs 44.1/48/96 k, 20 Hz–20 kHz | max 1.04 dB (a 1 kHz +12 dB bell: < 0.02 dB) |
| same, f0 16–19 kHz | max 1.78 dB |
| cuts / band pass (curve above −30 dB) | max 1.85 dB (f0 ≤ 10 k), 4.48 dB (16–19 k) |
| cramping: 16 kHz +12 dB Q 1 bell at 44.1 kHz, gain at 20 kHz | analog 9.65 dB · matched 8.72 dB · RBJ bilinear 1.64 dB |
| natural phase, 12 kHz +9 dB Q 1.5 bell at 48 k, up to 20 kHz | magnitude error 0.029 dB, phase error 0.61°, latency 48 |
| linear phase, 8192 taps at 48 k | magnitude error 0.005 dB (100 Hz–18 kHz), impulse symmetric to 2.6e-8, latency 4352 |
| PDC: a 0 dB band vs no EQ on a parallel track | zero latency −322 dBFS · natural −78 dBFS (resampler ripple) · linear −145 dBFS |
| dynamic band, external key (−30 dB threshold, −12 dB range, 1/30 ms) | 0.00 dB before · −12.00 dB keyed · 0.00 dB after; realtime == offline bit-exact |
| analyzer: −12 dB bell at 8 kHz, post − pre | −11.99 dB |
| CPU per instance, 8 bands (1 dynamic, 1 on side), stereo 48 kHz, ReleaseFast | zero latency 0.18 % · natural 2.11 % · linear (8192 taps) 0.91 % of one core |

## 9. Gaps and assumptions

Gaps (not done in this pass):
- Dynamic bands in linear phase run as minimum-phase IIR after the FIR (Pro-Q keeps them linear).
- Automation/modulation of band parameters is followed sample-accurately in zero-latency and
  natural modes; in linear phase the FIR follows project edits (graph swaps), not automation.
- Spectrogram (D16 asks for one): not built; the analyzer data path is ready for it.
- EQ Match, EQ Sketch, Spectrum Grab, instance list, brickwall cuts, all-pass shape, per-band
  phase blend, character modes: not built.
- Marquee multi-select and relative gain scaling of several bands: not built.
- Typed value entry ("2k") in the band panel: Return over a knob, or a digit (D193). Note names ("A4"): not built.
- Themes (D59): the EQ editor uses its own Pro-Q-matching palette constants, not tokens yet.
- Bypass in natural/linear mode is a hard switch (the graph latency changes with it).
- Resonant shelves are limited to Q 2 (beyond it the 44.1/48 kHz matched design cannot follow
  the analog curve near Nyquist).

Assumptions (Jorik unavailable; decided in the spirit of D61):
- Dynamic gain law: 1:1 above a 6 dB soft knee, capped by the range (no ratio control), as Pro-Q.
- Flat tilt gain = ±gain at the ends of a 10-octave span (slope gain/5 dB/oct through 0 dB at f).
- Tilt shelf = ±gain/2 around f.
- Cut "Q" above 0.707 adds resonance to the steepest section only.
- Collision = both spectra within 40 dB of the louder top and within 18 dB of each other.
- Analyzer: 8192-point Hann FFT on the reader's thread, range +6 dB … −60/90/120 dB, fall
  6–96 dB/s, tilt around 1 kHz, peak hold until cleared.
- Band solo is momentary and not saved (Pro-Q); band panel/menu/selection are view state.
- Project file version 5 (other branches bumping the version will need a merge).
- Close visual match to Pro-Q 3 (D61) implemented with our own drawing code and colours chosen to
  read like it: dark slate display, filled spectrum, yellow-white summed curve, coloured nodes.
