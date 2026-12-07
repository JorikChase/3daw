# R16 autotune experiment

Offline comparison of the M5 Tune building blocks (`src/dsp/pyin.zig`, `src/dsp/tune.zig`) against
alternatives. Write-up: `docs/research/R16-tune-shaper.md` §A4. Raw numbers: `results.md`.

    ./gen_fixtures.sh                      # optional: macOS `say` voices → fixtures/ (not committed)
    zig build run -Doptimize=ReleaseFast   # rewrites results.md, listening files in zig-out/listen/

- E1 detection: realtime pYIN (ours), offline pYIN Viterbi, plain YIN, low-latency YIN, on a synthetic
  singer with exact ground truth (clean / 20 dB / 10 dB SNR, male / female).
- E2 correction: Tune in A minor, output pitch vs intended notes.
- E3 shifting: TD-PSOLA (Tune) vs phase vocoder + resample with no / cepstral / true-envelope
  formant correction, scored against the voice's exact spectral envelope.
- E4 TTS voices: detector agreement, octave glitches, on-grid share after hard-tune.

Everything in `src/main.zig` was written for this experiment from the cited papers. The harness only
reads repo code; it changes nothing under `src/`.
