# WS-X — `.als` import (M2)

Owner files: `src/io/als.zig` (no fixtures added; tests build their sets, WAV and AIFF in a tmp dir and
reuse `experiments/R10-formats/fixtures/taigidechted.als`, skipped if the cwd is not the repo root).

## Integrator
Add to `src/io/root.zig`: `pub const als = @import("als.zig");` and `_ = als;` in its `test` block.
Standalone test: `zig test -lc --dep core -Mroot=src/io/als.zig -Mcore=src/core/root.zig` (repo root).

## API
`importAls(gpa, io, als_path, project_dir) !Result{ project, report }` (`Result.deinit(gpa)`).
`importAlsOpts(..., .{ .media = .locate_only })` writes nothing (corpus sweeps);
`importAlsBytes` takes the file bytes. Media is copied into `project_dir/media/NNNN-<stem>.wav`;
load samples afterwards with `project_file.loadMedia` as for any project.

## Mapping
- gunzip (`std.compress.flate`, plain XML also accepted) → own pull XML reader (`Xml`, `decode`).
- Tempo: `MainTrack|MasterTrack/DeviceChain/Mixer/Tempo/Manual` → `set_tempo`. Meter enum
  `(num-1) + 99·log2(den)` (R10 hypothesis) → `beats_per_bar` in quarter notes (6/8 → 3; odd /8 kept 4/4, reported).
- Audio tracks → `add_track` (EffectiveName, `Color` index → `clip_palette[i mod 16]`, tokens.json order),
  `Mixer/Volume` linear → dB, `Pan`, `Speaker` off → mute, `SoloSink` → solo.
- Arrangement `AudioClip` (`MainSequencer/Sample/ArrangerAutomation/Events`): `Time` → start ticks,
  `CurrentEnd-CurrentStart` → length, `SampleVolume` → clip gain, clip `Color` → palette (else track colour).
  Content start = `LoopStart` (+`StartRelative` when looping); warped clips map clip beats → seconds through
  `WarpMarkers` (piecewise linear), unwarped clips are taken as seconds already. Offset = seconds × file rate.
  Looping clips are unrolled into one core clip per pass (cap 4096). A clip that starts before its sample is
  shifted to where sound starts; parts past the sample end are dropped (counted).
- Straight warp = every marker segment at set-tempo/60 beats per second (±1e-4). Anything else plays
  unwarped from the mapped start and is counted.
- Samples: `<set dir>/RelativePath`, then `Path`, then RelativePath against up to 3 parent folders.
  WAV (PCM 8–32, float 32/64) copied verbatim; AIFF/AIFC (NONE/twos/sowt/fl32/fl64) converted to WAV
  (24-bit or float). FLAC/MP3/other and not-found → placeholder media (set's rate/length, 2 ch, no file),
  listed in `Report.missing` for relink.
- Reported, not imported: groups (flattened: children kept), returns, active sends, MIDI tracks/clips,
  devices, automated parameters, clip envelopes, session and take-lane clips, deactivated clips, pitch,
  fades, tempo automation.

## Open / assumed
- Unwarped clip loop markers are seconds (checked on the corpus: 32 beats at 156.52 BPM ↔ LoopEnd 12.267 s);
  `StartRelative` is non-zero only on looping clips (739 looped, 0 non-looped).
- Live colour index → our 16-colour palette by `mod 16` (no Live palette data used); a hue-ordered table
  can replace `liveColor` once D6-safe.
- Placeholder channel count is 2 (the set does not store it).
- Fades not mapped: Live's fade-length units (beats vs seconds) not confirmed yet.

## Corpus sweep (2026-12-06, read-only, `locate_only`, first 50 of `find ~ -name '*.als' -not -path '*/Backup/*'`)
33 / 33 real sets import without error; the 17 other paths are 16 AppleDouble `._*.als` sidecars on Google Drive
(`00 05 16 07`, rejected as `NotAbletonSet`) and 1 broken link. 245 audio tracks, 4757 arrangement clips →
5282 core clips (273 looped clips unrolled); 1146 clips warped off a straight 1:1 line (mostly sample tempo ≠
set tempo), 974 with fades, 507 pitched, 443 take-lane clips, 327 devices, 88 samples not found.
