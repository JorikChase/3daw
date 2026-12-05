# R10 experiment: `.als` reader

Clean-room reader for Ableton Live Sets (D2: only the gzipped XML that Live writes is read; no Live
binary is inspected). Stdlib Python 3, no dependencies.

```sh
python3 -I als_dump.py fixtures/taigidechted.als            # text summary
python3 -I als_dump.py --json --notes SET.als               # full JSON incl. every MIDI note
python3 -I als_dump.py --scan ~/Desktop/sound /Volumes/IORI/Desktop/sound   # robustness sweep
```

It lists: Live version and schema, tempo, scenes, locators, groove pool size; every track (type,
name, parent group, volume dB, pan, sends, frozen, on/off); devices with nested racks and chains
(built-ins by XML tag, plug-ins as `name [VST3|AU|VST2]`); arrangement, take-lane and session clips
(position, length, loop, audio file, sample rate, warp on/off, warp mode, warp markers, MIDI note
count); track automation with the target parameter resolved to `Track/Device/Param`.

## Fixture

`fixtures/taigidechted.als` (11.6 kB) is one of Jorik's own sets, saved by Live 12.2.7: two audio
tracks with a recorded take, two return tracks (Reverb, Delay). It holds no audio (an `.als`
only references files) and no client material.

## Result (2026-12-05)

- 346 of 346 real sets under `~/Desktop/sound` and `/Volumes/IORI/Desktop/sound` parse
  (Live 12.0.5, 12.0.15, 12.1, 12.2.7). The only 2 "failures" are a broken symlink (`groovy.als`).
  Totals: 4 264 tracks, 78 179 clips, 3 780 top-level devices, 373 automated parameters, 70 s.
- Largest set tested: `phonk_sort.als`, 2.09 MB gzip → 21.8 MB XML (10.4×), 516 k lines,
  82 tracks, 24 685 automatable parameters; full parse + dump in 0.83 s.
- 27 % of that XML is hex-encoded plug-in state blobs (`<Buffer>`, `<ProcessorState>`).

A Zig reader is deferred: the format is understood, and the Python reader is the reference the
Zig importer (M2+) will be golden-tested against.

## D25 additions

- `als_dump.py` also reads `.adg` rack presets (`GroupDevicePreset` → BranchPresets → DevicePresets):
  `python3 -I als_dump.py "…/LB Serum 2.adg"`
- `dither_probe.py`: black-box dither classifier for 16-bit exports.
  ```sh
  python3 -I dither_probe.py --make-probe probe.wav     # 24-bit probe to load into the DAW
  python3 -I dither_probe.py export_tpdf.wav …          # classify each export
  python3 -I dither_probe.py --self-test /tmp/dp        # 4/4 synthetic cases must pass
  ```
  The probe wav (about 1.5 MB) is generated, not committed. The Live render run is still pending (report §4).
