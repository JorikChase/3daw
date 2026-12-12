# live-devices: black-box calibration of Live's devices (D100)

These are the measuring tools behind `docs/tests/render-parity/report.md` §3e. They use only the
standard library, `src/io/wav.zig` and the DSP under test, and they are not part of `zig build`.

```
zig build-exe -O ReleaseFast --dep wav -Mroot=tools/live-devices/lab.zig -Mwav=src/io/wav.zig -femit-bin=/tmp/lab
zig build-exe -O ReleaseFast --dep wav --dep fm -Mroot=tools/live-devices/fmrender.zig \
  -Mwav=src/io/wav.zig -Mfm=src/dsp/fm.zig -femit-bin=/tmp/fmrender
zig build-exe -O ReleaseFast --dep eq --dep wav -Mroot=tools/live-devices/eqfit.zig --dep core \
  -Meq=src/dsp/eq.zig -Mwav=src/io/wav.zig -Mcore=src/core/root.zig -femit-bin=/tmp/eqfit
```

| tool | what it does |
|---|---|
| `lab levels/peaks` | RMS or peak per window: velocity curves, envelopes, static compression |
| `lab notes` | RMS 20–120 ms after each given onset (one value per note) |
| `lab bands` / `lab tf` | 1/3-octave levels / input → output transfer per 1/6 octave (Welch, H1) |
| `lab peakf` / `lab peaklist` | precise partial frequency / list of spectral peaks relative to f0 |
| `lab width` | mid, side, L/R correlation |
| `fmrender` | the FM synth (Operator model) over a note list, with every fitted constant overridable |
| `eqfit` | fits 3DAW EQ bands to a measured response; `eqfit apply` runs them over a file |
| `r5lab.py` | round 5 test set (report §3f): Simpler key/slope/Time < Key/Vol < Vel/filter tests, Operator routing (weak modulation), Tone, Time and slopes, Auto Filter types/cutoffs/LFO, Corpus one control at a time; one `.als` read by both Live and 3DAW |
| `r5live.py` | the Live side of that pass as `live_eval_python` snippets, each guarded by the set-path and Main = −inf checks |
| `r6beats.py` | round 6 Beats probe set (report §3h): noise bursts with known attacks at ×0.5/0.85/1.4 in every Transient Loop Mode, and parity media with a quiet 18.5–21 kHz "HF marker" band so sustained tones can be tracked; run its Live side with `r5live.py`'s guards (scratch set path, Main −inf, Post Mixer stems) |

## Rendering in Live, safely

Live runs in the background only, on a scratch set, one thread at a time.

- **Before any playback, set Main to −inf.** Record each stem at *Post Mixer*, which is pre-Main,
  and sum the master offline. Keep test signals around −12 dBFS peak.
- Live's recorder writes 24-bit and clips at 0 dBFS. Fit only on unclipped notes.
- Live can't save sets from the API. Write test material into the `.als` itself (as for
  `P4lab`) so that Live and the 3DAW importer read the same values. Otherwise read each parameter
  back from Live (value and display string) and drive the 3DAW DSP with those values.
