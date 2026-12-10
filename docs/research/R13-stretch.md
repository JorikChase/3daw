# R13 — Clip time-stretch and pitch-shift

Thread R13 · M4 stretch · decisions D2/D25 (clean room), D7 (Zig), D18 (Rubber Band only for pitch correction v1), D20 (.als interop) · 2026-12-07

## 1. Answer in 5 lines

1. **Three algorithms behind six Live-compatible modes.** *Phase vocoder* (Tones, Texture, Complex, Complex Pro), *Beats* (segment playback cut at onsets), *Re-Pitch* (variable-speed resampling). All three read the same warp map: timeline sample → source frame, built from the clip's warp markers.
2. **The phase vocoder uses phase-gradient heap integration** (Průša & Holighaus 2017). Both phase derivatives come from the analysis phases: the time derivative from the frame-to-frame phase advance, the frequency derivative from identity phase locking. Phases are computed once on the mid channel and applied to both channels, so the stereo image stays put. The heap is a bucket queue on the float exponent, about 1.5 dB per bucket, so each operation is O(1).
3. **Onset anchoring keeps transients sharp.** Any frame whose window holds an onset, or the clip's first sample, analyses the source at natural speed around that onset with its phases reset. The attack is then rebuilt sample-exact. Pre-echo drops from −5 dB to −145 dB in the click test. The stretch is absorbed by the frames between onsets. This is Bonada's idea (time-scale factor 1 around transients) carried out with anchored frames.
4. **Pitch is independent of tempo.** The clip is stretched by `ratio × pitch`, and that stream is read back at `pitch × media_rate/engine_rate` with a windowed-sinc reader. Before the inverse FFT the spectrum is cut at Nyquist/pitch, so shifting up does not alias. Media rate conversion happens in the same step.
5. **Measured:** about **1 % of one core per stereo voice** (Complex, 44.1 kHz media in a 48 kHz project; 0.6 % with no resampling; Complex Pro 1.5 %; Beats and Re-Pitch 0.4 %). A sine keeps its frequency within 0.2 % at 0.25×–4×. Output does not depend on block size: offline == realtime, bit-exact, for the same start point.

## 2. Options considered

References below are public papers and manuals, cited from memory and not re-fetched this session. No binary was looked at (D25).

| Approach | Strength | Weakness | Verdict |
|---|---|---|---|
| Classic phase vocoder (Flanagan & Golden 1966; Portnoff 1976; Dolson 1986) | tonal material, any ratio | phasiness, transient smear | base only |
| Identity / scaled phase locking (Laroche & Dolson 1999) | much less phasiness, cheap | peak picking is brittle on noise; transients still smear | its frequency-direction rule is reused |
| **Phase-gradient heap integration, PGHI** (Průša, Balazs & Søndergaard 2017; Průša & Holighaus, *Phase vocoder done right*, EUSIPCO 2017) | best tonal quality of the published PV variants, no peak picking | heap cost; transients still need handling | **chosen** (bucket-queue heap) |
| WSOLA (Verhelst & Roelands 1993) | time domain, crisp on speech and drums | warbles on polyphonic tonal material, ratio-dependent artefacts | not used; Beats covers drums better |
| Transient-aware PV (Röbel, DAFx 2003; Duxbury et al., AES 2002; Bonada, ICMC 2000) | keeps attacks | detector-dependent | **onset anchoring** (Bonada-style), with spectral-flux phase reset as fallback |
| HPSS + TSM (Driedger & Müller 2016 review) | separates percussive from harmonic | 2× cost, separation artefacts | later, if Complex Pro needs more |
| Rubber Band (GPL) | mature | external dependency; D18 limits it to pitch correction v1; Jorik prefers our own code | not used here |
| Commercial engines (élastique, Live's own) | — | closed | not studied beyond public behaviour |

What the modes do in Live, from the public Live manual ("Audio Clips, Tempo and Warping"): Beats keeps transient segments and loops or fades the gaps. Tones and Texture are grain/vocoder modes for monophonic and noisy material. Re-Pitch is a tape-style speed change. Complex and Complex Pro are for full mixes. Our mapping (`engine/graph.zig` `warpAlgo`):

| Mode | Algorithm | FFT / overlap | Transients |
|---|---|---|---|
| Beats | segments at onsets | — | sample-exact attacks |
| Tones | PV | 2048 / 4 | off |
| Texture | PV | 4096 / 4 | off |
| Re-Pitch | resampling along the map | — | (pitch follows speed; transpose ignored, as in Live) |
| Complex | PV | 4096 / 4 | onset anchoring |
| Complex Pro | PV | 4096 / 8 | onset anchoring |

## 3. Design details (`src/dsp/stretch.zig`)

- **Map.** Markers are `(source frame, content tick)` pairs. A clip's `offset` (source frame at its left edge) still says where it starts. The content tick at the left edge is the map's inverse at `offset`, so move, trim and split code did not change, and a tempo change only rebuilds the map in samples. Past the end markers the map continues with the slope of the end segments, as Live does.
- **Frame grid.** Synthesis frames sit at `u = k·Hs` in the stretched stream `u = pitch·rate·(t − clip_start)`. The analysis centre is `round(map(t(u)))`, or anchored near an onset. Each frame depends only on `k`, the source and the previous frame. A seek or a key change resets the voice at the frame grid point, so output is independent of block size. Realtime equals offline whenever both start at the same sample (`dsp` and `engine` tests check bit-exactness with block sizes 1…4096).
- **Phase.** Instantaneous frequency is `ω_k + princarg(φa − φa_prev − ω_k·Ha)/Ha`, with `Ha` the actual (integer) analysis hop. Heap order: previous-frame bins push time integration (trapezoid of the IF), current-frame bins push frequency propagation (`φs[k±1] = φs[k] + princarg(φa[k±1] − φa[k])`). Bins below −100 dB re the frame maximum keep their analysis phase. Phases are wrapped every frame so f32 holds up over long clips.
- **Onsets.** First-difference ("HFC") energy is taken over 256-frame blocks. An onset is a rise of ≥ 6 dB above the previous 4 blocks and above −60 dB, at least 50 ms after the last one. Its position is refined to the first sample reaching 30 % of the local peak, then moved 0.5 ms earlier. Onsets are computed once per media buffer on the control thread (`graph.OnsetCache`), and each graph copies them into its arena.
- **Beats** is stateless. At timeline `t` the segment `j` is the one holding `map(t)`. It plays from `onset_j` at `rate × pitch` from the time its onset maps to. It fades out over 4 ms before the next onset (slowed down) and crossfades over 4 ms when the next segment cuts it (sped up).
- **RT safety.** The renderer allocates 48 `Pv` voices (~300 KiB each, every page touched) when it is created. Warped clips claim voices by key (clip id + map + pitch + mode + media). A voice is reused when it was not used in the current segment, least recently used first. More than 48 PV clips sounding at once are counted (`pv_overflow`) and stay silent. Nothing allocates on the audio thread.
- **Fast path.** A warped clip whose markers run at the media's own speed with no pitch change plays through the plain bit-exact clip path. About a third of Jorik's warped clips are straight.

## 4. Measurements

Apple Silicon, ReleaseFast, one stereo voice, 10 s rendered in 512-sample blocks (`TDAW_BENCH=1 zig build test-dsp -Doptimize=ReleaseFast`):

| Case | CPU of one core |
|---|---|
| Complex 4096/4, 44.1 kHz media → 48 kHz, 0.9× tempo | 0.97 % |
| Complex, +3 semitones | 1.04 % |
| Complex Pro 4096/8 | 1.49 % |
| Tones 2048/4 | 0.92 % |
| Complex, 48 kHz media (no resampling) | 0.61 % |
| Beats | 0.40 % |
| Re-Pitch | 0.43 % |

Breakdown for Complex: phase integration 16.6 µs per frame (it was 141 µs with a binary heap), 4 FFTs of 4096 at about 15 µs each, plus the windowed-sinc reader (±16 taps) at about 0.4 %.

Quality tests (`src/dsp/stretch.zig`, `src/engine/tests.zig`):
- **Sine 440 Hz at 0.25×, 0.5×, 2× and 4×:** frequency within 0.2 %, RMS within 1 dB (no phasiness dips).
- **Pitch:** +12 st at 1:1, +7 st at 1.5×, −5 st with 44.1 kHz media all land within 0.3 % of the target frequency.
- **Click train (noise bursts) at 1.5×:**

  | | Rise 10→90 % | Pre-echo (40→4 ms before the attack) |
  |---|---|---|
  | anchored | ≤ 5 samples | −145 dB |
  | phase reset only | 360–720 samples | −4 to −8 dB |

- **Beats:** each burst is copied sample for sample from where its onset maps (interpolation error ≤ 1e-4).
- **Engine:** a warped clip at 2×, then the tempo halved, then +12 st. Re-Pitch gives 220 Hz at half speed; Beats and Tones keep 440 Hz. Realtime with odd blocks equals offline, bit-exact.
- **Real set (aishteru, 140 bpm loops in a 120 bpm set, ratio 1.167):** the perc track's onsets fall 100 % within 6 ms of the 1/16 grid when warped, against 69 % played unwarped. The full 64 s set renders offline at 104× realtime warped and 110× unwarped (plug-ins not loaded).

## 5. Gaps and next steps

- Stereo uses one phase shared from the mid channel. Material that is strongly decorrelated or out of phase (mid ≈ 0) gets its phase from a weak mid. A side-channel fallback per bin is cheap to add.
- Dense onsets closer than half a window (< 43 ms at 4096) make anchored zones meet. Frames then switch anchors mid-zone, which can sound like Beats mode. Complex Pro could shrink the window around such passages (multi-resolution).
- Formant preservation for Complex Pro (Live has a formants knob) is not done. A cepstral envelope correction step in the PV is the usual route.
- ~~Beats mode has no transient-loop or envelope options. Gaps are always silent fades.~~ Done (`src/dsp/beats.zig`, docs/tests/beats-quality): Preserve (transients or 1 Bar … 1/32), Transient Loop Mode (off / forward / back-and-forth) and Transient Envelope, crossfaded slice joins.
- Unwarped clips with transpose still drop the pitch (706 such clips in Jorik's sets). In Live these repitch and change speed.
- Warp marker editing in the UI (drag markers, add with double-click, quantise) comes next. The commands exist.
