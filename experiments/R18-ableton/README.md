# R18 experiments: Live 12 layout, palette, document model

Report: `docs/research/R18-ableton.md`. Clean-room (D2/D25): only XML that Live saved is read; nothing is decompiled.
Stdlib Python 3 and Zig 0.16, no dependencies.

| file | run | result (2026-12-07) |
|---|---|---|
| `als_features.py` | `python3 -I als_features.py sets.txt out.json` then `--summary out.json > sweep-summary.json` | 330/330 of Jorik's sets parsed in 32 s; counts per DOM feature (report §4.3–4.4) |
| `sweep-summary.json` | — | aggregate counts only (no set names or paths) |
| `rt_check.py` | `python3 -I rt_check.py sets.txt` | 318/330 byte-identical after parse + re-serialise; the 12 others were written by a non-Live generator |
| `ladder.py` | `python3 -I ladder.py --check` | preset greys from the measured L* ladder + 3DAW tint; all within 0.6 L* |
| `workspace_schema.zig` | `zig run experiments/R18-ableton/workspace_schema.zig -- design/presets/live12.zon` (repo root) | `ok: live12 · 12 nodes · 28 sections · 41 toggles · 20 colours · 24 roles` |

`sets.txt` is a list of `.als` paths, e.g.
`cd ~/Desktop/sound && find -L "$PWD" -name '*.als' -not -path '*/Backup/*' | sort > /tmp/sets.txt`.
