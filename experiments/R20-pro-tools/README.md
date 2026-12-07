# R20 experiments: Pro Tools interchange

Clean-room (D2/D25): only files Pro Tools writes for its user in open or plain formats. No `.ptx`
parsing (it is encrypted; we only sniff its magic to tell the user what to export instead).
No code from `ptformat` or Ardour's PT importer (both decrypt sessions). See
`docs/research/R20-pro-tools.md` §4.

## `ptinfo.py` — Session Info as Text reader

Reads *File > Export > Session Info as Text* and prints JSON in 3DAW terms (tracks → channels →
clips with fades, markers with ruler/track, plug-in names, online/offline media), with every time
converted to session samples where the text allows (Timecode incl. drop-frame and sub-frames,
Min:Sec, Samples, Feet+Frames; Bars|Beats cannot be resolved because the text has no tempo map).

```bash
python3 -I experiments/R20-pro-tools/ptinfo.py --summary SESSION.txt
python3 -I experiments/R20-pro-tools/ptinfo.py SESSION.txt > session.json
python3 -I experiments/R20-pro-tools/test_ptinfo.py
```

Tests:
- `fixtures/synthetic-session-info.txt` — hand-written by R20 from the layout in Avid's Reference
  Guide 2025.10 pp.676–679. Not a Pro Tools export.
- Fade pseudo-rows (`(fade in)`, `(cross fade)`, `(fade out)`) fold into the neighbouring clip.
- Timecode maths (29.97 DF, Min:Sec, Samples, Bars|Beats → unresolved).
- Optional: set `PTINFO_SAMPLES=<dir>` to parse real exports. Run on 2026-12-07 against three public
  exports from `orchetect/swift-daw-file-tools` (MIT; PT 2020.3 and 2023.12, 23.976 / 24 fps,
  fades, stereo tracks, five marker rulers + track markers): all parsed with no warnings, positions
  checked by hand against the timecode columns. They are not vendored here; the repo has 21 such
  files (every time format, UTF-8 and TextEdit encodings) for a fuller run.

Findings that matter for an importer:
- Text gives positions, names, mute, channel layout, markers (ruler + track markers since 2023.12),
  plug-in **names**, comments, user delay, inactive/hidden state. It does **not** give source
  offsets, fade shapes, clip gain, automation, routing, sends, tempo map, or alternate playlists.
- Pair it with an AAF of the same session (offsets, clip gain, volume/pan automation, media) and a
  MIDI export (tempo/meter/markers/notes): the three together are the best legitimate picture.

## Next experiments (not done)

- AAF reader probe with pyaaf2 (MIT) against LibAAF's public Pro Tools test AAFs (`PT_Fades*.aaf`,
  `PT_Audio_Levels-*.aaf`, multichannel) — needs a download approval, so left for the next round.
- `.ptx` magic sniff (PRONOM fmt/1727 signature) → "export AAF + Session Info + MIDI" message.
