# R26 A/B: current stretch vs the `hq` prototype

2026-12-10 · branch `claude/r26-warp` · research: [`docs/research/R26-warp.md`](../../research/R26-warp.md) · harness: `src/dsp/stretch_r26.zig`

## How to reproduce

```
TDAW_R26_OUT=$PWD/docs/tests/r26-warp zig build test-dsp -Doptimize=ReleaseFast
python3 -I docs/tests/r26-warp/make_tables.py docs/tests/r26-warp/results.json
```

- `TDAW_R26_ALLWAV=1` writes WAVs for every ratio. By default only 0.5× and 2× are written, to keep the repo small.
- `TDAW_R26_HQ=long_n,split,beta,hi_n,hpss,lo_anchor,rise_db` overrides the `hq` settings for sweeps.
- `zig build test-dsp -Doptimize=ReleaseFast` reports a failure on `main` as well, before any R26 change. The test binary itself passes (135/0), and the Debug `zig build test-dsp` succeeds.

## Method

Every signal is synthesized from parameter tracks, so the ideal stretch is known exactly. It is the same synthesis with every track read at τ = t / ratio: envelopes, LFOs, vibrato, vowel morphs and drum-hit times scale with the ratio; frequencies and each drum hit's own waveform do not. Everything is mono, 48 kHz, with a 2.5 s source.

| Signal | What it is |
|---|---|
| `pad` | 12-TET C3–E3–G3–C4 chord, 16 harmonics per note, independent 0.3–0.5 Hz amplitude swells |
| `tet19` | 19-TET chord on D3: steps −19, 0, 6, 11, 16, with 12 saw-like harmonics each. Many partials are only 3–30 Hz apart. |
| `drums` | 120 bpm 8ths: kick (sweep 148→48 Hz), snare (185 Hz + noise), hats; deterministic noise per hit |
| `voice` | Additive glottal source, 3 notes with 60 ms glides, 5.5 Hz ±35 ¢ vibrato, /a/→/i/→/u/ formants |
| `mix` | `pad` × 0.7 + `drums` |

Measures:
- **SC**: spectral convergence ‖|Y| − |R|‖ / ‖R‖ against the ideal reference on a 2048/512 Hann STFT. Lower is better.
- **¢ mean / ¢ max / missed**: partial-frequency error, amplitude-weighted. Covers every partial with no neighbour within 15 Hz and within 40 dB of the strongest, measured at 35/50/65 % of the output with a 16384 Hann window and a parabolic peak. "Missed" means no peak within ±2 bins. The ideal reference scores 0.18–0.30 ¢ on this measure, which is the analysis floor.
- **level dB**: mean |partial level error| against the reference.
- **f0 ¢**: voice f0 error from harmonics 1–3 per 4096 frame against the known track. The value in parentheses is the reference's own score, i.e. the floor.
- **pre-echo HF / LF**: energy in [−30, −3] ms vs [0, 30] ms around each hit, on the 2nd difference (HF) and on the plain signal (LF, dominated by the kick body). The value in parentheses is the ideal reference. At 0.5× the hits are only 125 ms apart, so the reference's own pre-echo window holds the previous hit's tail.
- **rise**: 10→90 % rise of the HF envelope. **timing**: |onset shift| against the reference.
- **CPU**: % of one Apple Silicon core while rendering, mono, ReleaseFast, 512-sample blocks.

Modes:
- `complex` is 3DAW's Complex (PGHI PV 4096/4, onset anchoring).
- `complex_pro` is 3DAW's Complex Pro (4096/8): the "current stretch" baseline.
- `beats` is 3DAW's Beats.
- `hq` is the R26 prototype with its defaults (`HqParams`): 8192/8 PV below ~1.9 kHz, anchored only at low-band attacks, plus the Complex Pro voice above.

## Summary (mean over the four ratios)

| | Complex Pro (now) | hq | change |
|---|---|---|---|
| pad SC | 0.322 | **0.120** | −63 % |
| pad partial level err | 0.46 dB | **0.06 dB** | |
| 19-TET SC | 0.310 | **0.221** | −29 % |
| 19-TET ¢ mean / max | 0.62 / 8.7 ¢ | **0.19 / 0.9 ¢** | analysis floor is 0.18 ¢ |
| 19-TET partials lost | 5 of 66 | **0 of 66** | |
| 19-TET level err | 0.67 dB | **0.10 dB** | |
| mix ¢ mean (pad partials under drums) | 11.8 ¢ | **3.8 ¢** | |
| mix level err | 1.82 dB | **1.03 dB** | |
| drums pre-echo HF / LF | −50.1 / −20.9 dB | −50.0 / −20.8 dB | same |
| drums SC | **0.375** | 0.411 | +10 % (worse) |
| mix SC | **0.375** | 0.405 | +8 % (worse) |
| voice SC | **0.051** | 0.101 | worse: vibrato in the long window |
| voice f0 err | **8.95 ¢** | 10.0 ¢ | worse |
| CPU (mono) | 0.75 % | 1.7 % | about 2.2× |

Beats remains best on the drum-only loop (SC 0.22, pre-echo −76 dB), as expected: it copies the hits.

## Per-case results


### pad

| ratio | mode | SC | ¢ mean | ¢ max | missed | level dB | CPU % |
|---|---|---|---|---|---|---|---|
| 0.5× | complex | 0.166 | 0.39 | 5.3 | 2/84 | 0.68 | 0.40 |
| 0.5× | complex_pro | 0.296 | 0.47 | 7.0 | 3/84 | 0.87 | 0.93 |
| 0.5× | beats | 0.345 | 0.30 | 0.6 | 0/84 | 2.30 | 0.35 |
| 0.5× | hq | 0.144 | 0.30 | 1.4 | 2/84 | 0.12 | 1.88 |
| 0.8× | complex | 0.305 | 0.52 | 10.1 | 9/84 | 0.31 | 0.45 |
| 0.8× | complex_pro | 0.355 | 0.40 | 5.8 | 8/84 | 0.39 | 0.86 |
| 0.8× | beats | 0.219 | 0.30 | 0.6 | 0/84 | 1.05 | 0.31 |
| 0.8× | hq | 0.092 | 0.32 | 3.3 | 3/84 | 0.05 | 2.12 |
| 1.25× | complex | 0.263 | 0.53 | 7.1 | 0/84 | 0.36 | 0.46 |
| 1.25× | complex_pro | 0.270 | 0.67 | 6.9 | 2/84 | 0.17 | 0.79 |
| 1.25× | beats | 0.445 | 0.30 | 0.6 | 0/84 | 1.61 | 0.28 |
| 1.25× | hq | 0.097 | 0.33 | 2.8 | 0/84 | 0.03 | 1.75 |
| 2× | complex | 0.368 | 0.29 | 1.8 | 8/84 | 0.41 | 0.39 |
| 2× | complex_pro | 0.367 | 0.33 | 2.6 | 9/84 | 0.39 | 0.78 |
| 2× | beats | 0.740 | 0.19 | 0.6 | 28/84 | 11.37 | 0.15 |
| 2× | hq | 0.147 | 0.31 | 0.6 | 6/84 | 0.02 | 1.84 |

### tet19

| ratio | mode | SC | ¢ mean | ¢ max | missed | level dB | CPU % |
|---|---|---|---|---|---|---|---|
| 0.5× | complex | 0.378 | 0.57 | 9.2 | 3/66 | 1.05 | 0.32 |
| 0.5× | complex_pro | 0.374 | 0.81 | 10.9 | 5/66 | 1.51 | 0.68 |
| 0.5× | beats | 0.165 | 0.18 | 0.4 | 0/66 | 0.00 | 0.24 |
| 0.5× | hq | 0.211 | 0.18 | 0.4 | 0/66 | 0.17 | 1.50 |
| 0.8× | complex | 0.383 | 0.36 | 9.4 | 6/66 | 0.12 | 0.33 |
| 0.8× | complex_pro | 0.364 | 0.39 | 8.8 | 6/66 | 0.10 | 0.64 |
| 0.8× | beats | 0.147 | 0.18 | 0.4 | 0/66 | 0.00 | 0.25 |
| 0.8× | hq | 0.213 | 0.18 | 0.4 | 0/66 | 0.05 | 1.41 |
| 1.25× | complex | 0.252 | 1.05 | 14.0 | 6/66 | 0.13 | 0.32 |
| 1.25× | complex_pro | 0.254 | 1.02 | 14.0 | 6/66 | 0.11 | 0.62 |
| 1.25× | beats | 0.436 | 0.18 | 0.4 | 0/66 | 0.00 | 0.21 |
| 1.25× | hq | 0.220 | 0.20 | 2.3 | 0/66 | 0.04 | 1.39 |
| 2× | complex | 0.252 | 0.37 | 2.9 | 3/66 | 0.67 | 0.33 |
| 2× | complex_pro | 0.248 | 0.26 | 1.0 | 3/66 | 0.95 | 0.62 |
| 2× | beats | 0.719 | 0.12 | 0.4 | 22/66 | 11.80 | 0.14 |
| 2× | hq | 0.239 | 0.18 | 0.4 | 0/66 | 0.15 | 1.37 |

### drums

| ratio | mode | SC | pre-echo HF dB (ideal) | pre-echo LF dB (ideal) | rise ms | timing ms | CPU % |
|---|---|---|---|---|---|---|---|
| 0.5× | complex | 0.439 | -47.8 (-21.6) | -20.8 (-7.9) | 0.78 | 4.57 | 0.33 |
| 0.5× | complex_pro | 0.439 | -49.4 (-21.6) | -20.9 (-7.9) | 0.78 | 4.57 | 0.67 |
| 0.5× | beats | 0.245 | -23.6 (-21.6) | -11.5 (-7.9) | 5.27 | 0.17 | 0.25 |
| 0.5× | hq | 0.450 | -49.4 (-21.6) | -20.3 (-7.9) | 0.78 | 4.57 | 1.56 |
| 0.8× | complex | 0.220 | -50.1 (-38.5) | -21.1 (-15.9) | 0.84 | 4.43 | 0.38 |
| 0.8× | complex_pro | 0.212 | -50.3 (-38.5) | -21.0 (-15.9) | 0.78 | 4.43 | 0.77 |
| 0.8× | beats | 0.143 | -39.8 (-38.5) | -17.1 (-15.9) | 6.05 | 0.10 | 0.26 |
| 0.8× | hq | 0.226 | -50.3 (-38.5) | -20.8 (-15.9) | 0.78 | 4.43 | 1.72 |
| 1.25× | complex | 0.242 | -50.3 (-59.8) | -20.8 (-29.4) | 0.78 | 0.12 | 0.39 |
| 1.25× | complex_pro | 0.238 | -50.3 (-59.8) | -20.8 (-29.4) | 0.78 | 0.12 | 0.77 |
| 1.25× | beats | 0.194 | -120.0 (-59.8) | -120.0 (-29.4) | 1.78 | 0.13 | 0.19 |
| 1.25× | hq | 0.275 | -50.2 (-59.8) | -21.0 (-29.4) | 0.78 | 0.12 | 1.71 |
| 2× | complex | 0.613 | -50.3 (-100.0) | -20.7 (-67.2) | 0.78 | 0.46 | 0.41 |
| 2× | complex_pro | 0.611 | -50.3 (-100.0) | -20.7 (-67.2) | 0.78 | 0.46 | 0.81 |
| 2× | beats | 0.297 | -120.0 (-100.0) | -120.0 (-67.2) | 0.78 | 0.46 | 0.13 |
| 2× | hq | 0.692 | -50.1 (-100.0) | -21.0 (-67.2) | 0.78 | 0.46 | 1.67 |

### voice

| ratio | mode | SC | f0 ¢ (ideal) | CPU % |
|---|---|---|---|---|
| 0.5× | complex | 0.095 | 16.1 (15.1) | 0.43 |
| 0.5× | complex_pro | 0.074 | 17.6 (15.1) | 0.81 |
| 0.5× | beats | 1.090 | 20.7 (15.1) | 0.25 |
| 0.5× | hq | 0.150 | 17.6 (15.1) | 1.88 |
| 0.8× | complex | 0.065 | 11.2 (10.5) | 0.41 |
| 0.8× | complex_pro | 0.037 | 11.2 (10.5) | 0.76 |
| 0.8× | beats | 0.830 | 26.5 (10.5) | 0.24 |
| 0.8× | hq | 0.063 | 12.5 (10.5) | 1.68 |
| 1.25× | complex | 0.055 | 5.6 (5.5) | 0.41 |
| 1.25× | complex_pro | 0.035 | 4.8 (5.5) | 0.72 |
| 1.25× | beats | 0.886 | 35.6 (5.5) | 0.19 |
| 1.25× | hq | 0.066 | 4.1 (5.5) | 1.60 |
| 2× | complex | 0.065 | 3.4 (2.4) | 0.36 |
| 2× | complex_pro | 0.057 | 2.1 (2.4) | 0.70 |
| 2× | beats | 1.084 | 42.8 (2.4) | 0.13 |
| 2× | hq | 0.126 | 5.8 (2.4) | 1.56 |

### mix

| ratio | mode | SC | ¢ mean | ¢ max | missed | level dB | pre-echo HF dB (ideal) | pre-echo LF dB (ideal) | rise ms | timing ms | CPU % |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 0.5× | complex | 0.439 | 23.90 | 63.1 | 12/76 | 3.02 | -47.1 (-21.6) | -10.9 (-6.8) | 0.84 | 4.57 | 0.34 |
| 0.5× | complex_pro | 0.440 | 23.32 | 62.7 | 11/76 | 2.73 | -48.3 (-21.6) | -10.9 (-6.8) | 0.84 | 4.57 | 0.72 |
| 0.5× | beats | 0.258 | 19.97 | 37.5 | 13/76 | 1.89 | -23.6 (-21.6) | -7.3 (-6.8) | 5.27 | 0.17 | 0.23 |
| 0.5× | hq | 0.449 | 9.21 | 33.8 | 7/76 | 2.31 | -48.3 (-21.6) | -10.3 (-6.8) | 0.84 | 4.57 | 1.58 |
| 0.8× | complex | 0.235 | 9.52 | 40.2 | 10/79 | 1.52 | -48.8 (-38.5) | -10.8 (-9.6) | 0.84 | 4.43 | 0.41 |
| 0.8× | complex_pro | 0.229 | 9.67 | 39.9 | 8/79 | 1.90 | -48.8 (-38.5) | -10.7 (-9.6) | 0.84 | 4.43 | 0.76 |
| 0.8× | beats | 0.173 | 10.18 | 22.4 | 4/79 | 1.73 | -39.7 (-38.5) | -9.3 (-9.6) | 6.05 | 0.10 | 0.24 |
| 0.8× | hq | 0.240 | 3.35 | 16.6 | 3/79 | 1.02 | -48.9 (-38.5) | -10.6 (-9.6) | 0.78 | 4.43 | 1.67 |
| 1.25× | complex | 0.260 | 5.37 | 31.8 | 4/79 | 0.67 | -48.8 (-53.5) | -10.6 (-11.7) | 0.84 | 0.12 | 0.41 |
| 1.25× | complex_pro | 0.256 | 9.13 | 37.5 | 4/79 | 1.10 | -48.8 (-53.5) | -10.6 (-11.7) | 0.84 | 0.12 | 0.78 |
| 1.25× | beats | 0.253 | 4.31 | 15.0 | 3/79 | 2.12 | -120.0 (-53.5) | -120.0 (-11.7) | 1.83 | 0.13 | 0.20 |
| 1.25× | hq | 0.287 | 1.66 | 10.0 | 2/79 | 0.60 | -48.8 (-53.5) | -10.8 (-11.7) | 0.78 | 0.12 | 1.70 |
| 2× | complex | 0.576 | 6.02 | 22.4 | 10/82 | 1.56 | -48.7 (-60.9) | -10.5 (-12.9) | 0.84 | 0.46 | 0.42 |
| 2× | complex_pro | 0.575 | 5.18 | 21.7 | 12/82 | 1.55 | -48.7 (-60.9) | -10.5 (-12.9) | 0.84 | 0.46 | 0.86 |
| 2× | beats | 0.409 | 3.85 | 19.9 | 17/82 | 5.92 | -120.0 (-60.9) | -120.0 (-12.9) | 0.84 | 0.46 | 0.14 |
| 2× | hq | 0.645 | 0.93 | 6.8 | 7/82 | 0.20 | -48.7 (-60.9) | -10.8 (-12.9) | 0.84 | 0.46 | 1.85 |

## Parameter sweep (hq only, mean over ratios)

Columns: pad SC, 19-TET SC, 19-TET ¢ mean / max, 19-TET level dB, drums SC, drums pre-echo HF / LF dB, voice SC, voice f0 ¢, mix SC, mix ¢ mean.

Configuration key: `long_n, split, beta, hi_n[, hpss, lo_anchor[, rise_db]]`.
- Rows without `hpss` are the first prototype: HPSS on, with harmonic `long_n` + `hi_n` voices and the percussive part through the anchored 4096/4 voice.
- `b…,0,1` anchors the low band at every onset.
- `c…` anchors it only at onsets that pass `lowOnsets`.

| config | pad | 19-TET | 19-TET ¢ | lvl | drums | pre HF / LF | voice | f0 | mix | mix ¢ |
|---|---|---|---|---|---|---|---|---|---|---|
| `16384,0.05,1,4096` | 0.352 | 0.415 | 0.38 / 2.1 | 2.72 | 0.458 | -32.5 / nan | 0.260 | 10.6 | 0.469 | 4.3 |
| `16384,0.05,2,4096` | 0.448 | 0.521 | 1.26 / 10.3 | 5.92 | 0.444 | -39.2 / nan | 0.263 | 10.1 | 0.449 | 8.2 |
| `8192,0.05,2,4096` | 0.408 | 0.506 | 0.88 / 7.8 | 4.72 | 0.428 | -39.3 / nan | 0.176 | 10.1 | 0.436 | 8.7 |
| `b16384,0.05,1,4096,0,0` | 0.333 | 0.323 | 0.18 / 0.4 | 0.22 | 0.457 | -47.0 / -12.1 | 0.251 | 10.3 | 0.450 | 2.0 |
| `b8192,0.05,1,4096,0,0` | 0.219 | 0.302 | 0.19 / 0.9 | 0.14 | 0.434 | -46.5 / -13.4 | 0.118 | 10.0 | 0.426 | 1.9 |
| `b8192,0.05,1,4096,0,1` | 0.121 | 0.222 | 0.19 / 0.9 | 0.10 | 0.369 | -50.1 / -20.8 | 0.093 | 10.0 | 0.372 | 10.1 |
| `c8192,0.05,1,4096,0,1,6` | 0.121 | 0.222 | 0.19 / 0.9 | 0.10 | 0.411 | -50.0 / -20.8 | 0.154 | 10.0 | 0.405 | 3.9 |
| `c8192,0.08,1,4096,0,1,6` | 0.120 | 0.221 | 0.19 / 0.9 | 0.10 | 0.411 | -50.0 / -20.8 | 0.101 | 10.0 | 0.405 | 3.8 |
| `c16384,0.05,1,4096,0,1,6` | 0.142 | 0.219 | 0.18 / 0.4 | 0.06 | 0.398 | -50.1 / -20.5 | 0.253 | 10.3 | 0.394 | 7.6 |

What the sweep shows:
1. **The HPSS hybrid is worse than the plain two-band split.** Every partial the soft mask splits between the harmonic and percussive voices is rebuilt twice, with phases that disagree, so the copies interfere: about 2.7 dB of partial level error. A margin of β = 2 pushes more tonal energy into the percussive voice and makes this worse (5.9 dB).
2. **Two bands without HPSS** fix the level error (0.1–0.2 dB) and the 19-TET resolution (0 partials lost).
3. **Anchoring the long band at every onset** gives back Complex Pro's drum pre-echo. However, it re-anchors the pad at every hat in the mix (10 ¢). Anchoring only at low-band attacks (`lowOnsets`, ≥ 6 dB rise below the crossover) keeps both: pre-echo is the same as Complex Pro, and mix error is 3.8 ¢.
4. **8192 vs 16384:** 16384 halves the remaining 19-TET max error (0.4 vs 0.9 ¢) but doubles the voice and pad damage. 8192 is the better default.
5. **Moving the crossover from 0.05 to 0.08** (1.2 → 1.9 kHz) helps the voice (SC 0.154 → 0.101) and costs nothing elsewhere.

## Audio

`audio/` holds, for each signal:
- `*-source.wav`;
- for 0.5× and 2×: `-ideal` (the reference), `-complex_pro`, `-hq`, and `-beats` for drums and mix.

All files are 16-bit mono 48 kHz.
