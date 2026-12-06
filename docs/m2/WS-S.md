# WS-S — shaper DSP, fades, smoothing (M2)

Files: `src/dsp/shaper.zig`, `src/dsp/fade.zig`, `src/dsp/smooth.zig`. No fixtures: every golden
reference is computed inside the test by an independent implementation or closed form.

## API
- `shaper.evalShape(*const Shape, cycle_pos) f32` (phase applied; `evalCurve` without phase),
  `cycleLength(shape, bpm, fs)` in samples (4/4; `cycleLengthSig` takes beats_per_bar), `rateQuarters`.
- `Shaper.prepare(gpa, fs, max_window_seconds)` (only allocation; 0 = no time-remap ring), `deinit`,
  `setShape`, `setChangeMs` (default 5 ms), `setXfadeMs` (1–5, default 2), `reset`,
  `processAt(song_tick_start, bpm, left, right)`, `processAtSample(x0, bpm, l, r)`.
  Fields: `anchor` (clip-pinned lane: `clip.start`), `beats_per_bar`.
- `fade.curve/gainAt/gainAtTick(&clip, rel_tick)`, `Fades.fromClip(&clip, bpm, fs).apply(l, r, clip_rel_sample)`.
- `smooth.OnePole`, `OnePoleN(n)` (biquad coefs, stays stable), `LinearRamp`, `onePoleCoef`,
  `default_eq_tau_ms = 5` (τ: 63 % at τ, 99 % at ~4.6τ).

## Semantics chosen (core is frozen, so these live in DSP)
- `bend` shapes the segment ending at the point (R7 exponential, k = 6·bend). Equal x = step.
- Volume gain 1−depth(1−y); pan pv = depth(2y−1), √2-normalised constant power (unity at centre,
  +3 dB on the hard side, as R7); filter = 12 dB/oct TPT SVF LP, Q 0.707, fc 20·1000^v, v smoothed
  τ = 1 ms in log domain, clamp 0.45·fs (at rest it is a 20 kHz LP, not a bypass); time = R7 lookback
  in a window of one cycle, read ≤ now, Catmull-Rom, jumps > 4 samples crossfade linearly.
- Live `setShape` ramps; a second call mid-ramp is queued (latest wins).
- `processAt` snaps a tick-rounded block start back to the integer sample when within half a tick.
- A seek (block start ≠ previous end ± 1 sample) clears time-remap history; reads clamp to what exists.

## Notes for integrator / WS-D
- `add_shaper_lane(.pan)` keeps the default points (y = 1) → hard right at depth 1. Seed y = 0.5 for pan.
- No smoothing/declick field exists in `core.Shape`; vertical steps in volume/pan are exact (they click
  by design). R7 §7.5 wants 0–20 ms smoothing: needs a core field later.
- Time-remap ring: 4 bars at 60 BPM = 16 s → `prepare(gpa, fs, 16)` ≈ 8 MB stereo at 48 kHz.

## Results (`zig test`, Debug and ReleaseFast)
Nulls vs reference: volume −154.7, pan −149.8, filter static vs RBJ biquad −162.6, filter modulated vs
Zavalishin SVF −151.0, time-remap stutter/reverse vs analytic reads −156.5, fades ≤ −120 dBFS.
Continuity (max |Δ| after a mid-block change, bound): volume 0.0019/0.0025, depth 0.0021/0.0025,
volume→pan 0.0019/0.0025, pan 0.0046/0.005, filter 0.0131/0.0144 (sine's own 0.0131),
→time 0.0131/0.0265. Instant-switch negative control clicks (> 0.4).
