# render-parity: D100 null tests, Live vs 3DAW

`parity.zig` compares one render against a reference and prints one JSON line. It is the
measuring half of the D100 render-parity gate (`docs/tests/render-parity/report.md`). Standard
library and `src/io/wav.zig` only; not part of `zig build`:

```
zig build-exe -O ReleaseFast --dep wav -Mroot=tools/render-parity/parity.zig \
  -Mwav=src/io/wav.zig -femit-bin=/tmp/parity
```

```
parity cmp <ref.wav> <test.wav> [test_skip_samples] [max_lag] [clip] [lp|hp <Hz>]
```

| field | meaning |
|---|---|
| `lag`, `frac_lag` | test vs reference offset in samples (cross-correlation over the loudest 3 s; `frac_lag` = parabolic peak) |
| `rms_ref`, `rms_test`, `peak_*` | levels in dBFS over the aligned overlap |
| `res_rms`, `res_peak` | the difference signal (test − ref) in dBFS |
| `null_db` | residual energy relative to the reference (dB; −∞ = identical) |
| `gain_db`, `null_gm_db` | level offset of the test, and the null after removing it |
| `corr` | Pearson correlation |
| `lufs_ref`, `lufs_test` | BS.1770-4 integrated loudness |
| `worst_s`, `worst_null_db` | the worst 1-second window (windows under −60 dBFS are skipped) |
| `bitexact` | every sample within half a 24-bit LSB |

Options: `clip` clamps the test file to the 24-bit range first (Live's recorder writes 24-bit
integer, so a master over 0 dBFS is clipped there but not in a float render); `lp`/`hp <Hz>`
filter both files (4th-order Butterworth) to see where a residual lives.

## How the Live side is rendered

Live's API has no export. The reference renders are real-time recordings made through the
LiveBridge MCP server on a scratch copy of the set: one new audio track per source (every track,
group and return, input = that track at **Post Mixer**, monitoring off) plus one on **Resampling**
(the master), all armed, arrangement record with punch-in/out on the range, transport from song
time 0. One pass records every stem at once, sample-aligned. Files are 24-bit at Live's engine
rate. Recorder placement was checked with a single-sample click: bit-exact, at the right sample.

The 3DAW side is `render_export` (mode `all`, f32, no dither) from tick 0 over the same range,
after `project_open_als` of the same scratch copy, in a private headless instance
(`--headless --no-audio --no-plugin-scan --prefs <scratch>`).
