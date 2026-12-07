# R19 — FL Studio `.flp` read-only dumper (clean-room)

Two small Python 3 scripts that read the bytes FL Studio writes. Nothing of FL Studio itself is
opened, decompiled or traced (D2, D25). Event ids and struct layouts come from public,
independent documentation, chiefly PyFLP's docs (GPL-3.0 project, studied, not copied or imported);
see `docs/research/R19-fl-studio.md` §4 for the table and sources.

| Script | What it prints |
|---|---|
| `flp_scan.py` | Header (format, channel count, PPQ), FL version, a histogram of every event id with payload sizes. Knows nothing about meanings — good for spotting new ids in newer FL versions. |
| `flp_dump.py` | Structure: channels (type, target mixer insert, generator plug-in, state size), patterns (notes, step notes), arrangements (playlist items: pattern/channel ref, position, length, playlist track), mixer (inserts, slot records, routing), param record counts. Names are hidden unless `--names`. |

```bash
python3 -I experiments/R19-flp/flp_dump.py path/to/project.flp
```

## Result on the one sample found (2026-12-07)

Jorik's own `~/Desktop/sound/jjjj.flp` (FL 20.0.5.91, 108 KB). Not committed (never
commit anyone's music); only these counts are:

```
FL 20.0.5.91  PPQ 96  tempo 120.0  4/4  header channel count 5
channels: 5, all type 2 (native generator), each with its own target insert (1-4, one on 0)
  generator states 32 B … 19.9 KB, all FL-native generators → opaque to us
pattern 1: 31 notes (19 of them step-sequencer notes = length 0) on channels 0-4
arrangement 0: 1 playlist item (pattern 1, 768 ticks = 2 bars, playlist track 2), 33 track records
mixer: 127 inserts, 1270 slot records (127 × 10), 125 inserts route only to master
       4697 mixer param records (12 bytes each); 33 playlist-track records of 62 bytes
```

What it confirmed against the public docs:

- `FLhd` (6 bytes: format i16, channel count u16, PPQ u16) then `FLdt` with a TLV event stream; ids
  0–63 carry 1 byte, 64–127 2 bytes, 128–191 4 bytes, 192–255 a varint length + data.
- Notes are 24-byte records; step-sequencer steps are notes of length 0 inside the pattern.
- Playlist items in FL 20 are 32 bytes; a pattern clip stores `20480 + pattern index`; the
  playlist track is stored reversed (`499 − index`); start/end offsets −1.0 mean "untrimmed".
- Mixer: 127 inserts × 10 slots in this FL 20 file; routing is one byte per destination insert.
- Text is UTF-16LE except the version string.

Needs more samples (open): FL 21 / 2024 / 2025 files, a project with audio clips, automation
clips, layer channels, sends between inserts, several arrangements, time markers, VST plug-ins
(Fruity Wrapper state), and grouped/coloured playlist tracks.
