# 3DAW

Open-source DAW: a faithful Ableton-Live-style workflow, a Zig audio engine, live multiplayer over
P2P, a built-in FX suite, and a built-in MCP server for modding and automated UI/UX testing.

Status: **early access, macOS** (2026-12-11). Packaged releases update themselves from
[GitHub Releases](https://github.com/JorikChase/3daw/releases); see [docs/release.md](docs/release.md).

## What works today

- **Live-style by default:** Arrange + Session with track headers on the right, returns and Main at
  the bottom, overview strip, locators, the Live control bar and browser (Collections, Places,
  content filters). Other workspaces and looks sit in one menu next to the gear and in ⇧Space.
- **Editing as in Live:** time selections, insert marker, Space plays from the selection, arrows
  move the selected material, R reverses, ⌘D duplicates, Shift-drag stretches clips, F1–F8
  activators, ⌘R rename, track reordering and nested group tracks (⌘G).
- **Clip View:** Clip / Sample / Notes / Envelopes boxes, a sample editor with warp markers,
  transients and a spectrogram view, and the piano roll for MIDI clips.
- **Warping:** Re-Pitch, Beats (Preserve, Transient Loop, Envelope), Tones, Texture, Complex,
  Complex Pro, and 3DAW's own Complex Pro HQ (per-band windows).
- **Rendering:** WAV and our own MP3 encoder from a Live-style export dialog (⇧⌘R).
- **Safety:** crash recovery of unsaved work, missing-media search and relink, sandboxed plug-ins
  (VST3 / AU / CLAP) that can crash without taking the app down.
- **Instruments and FX:** sampler rack, a genre pattern library, Specimen, EQ, dynamics, reverb,
  Shaper, analysers.
- **Interchange:** Ableton `.als` and AAF import/export, MIDI files.
- **Ableton Link:** tempo, beat phase and (optionally) start/stop shared with Link apps on the
  network, through Ableton's open-source Link SDK (Settings ▸ Link and the control bar's switch).

## Docs

- [docs/guide/](docs/guide/README.md): user guide for testers (desktop + https://3die.fr/3daw/)
- [docs/DECISIONS.md](docs/DECISIONS.md): the binding decision log
- [docs/live-layout-target.md](docs/live-layout-target.md): the Live layout checklist
- [docs/tests/](docs/tests/): user tests with screenshots, audio and A/B reports for each feature
- [docs/SPEC.md](docs/SPEC.md), [docs/RESEARCH.md](docs/RESEARCH.md): specification and research threads
- [design/tokens.json](design/tokens.json): design tokens (the app loads the same file)

## Build

```bash
sh src/ui/fetch-deps.sh               # Dawn (WebGPU) + fonts
sh src/plugins/fetch-deps.sh          # JUCE (VST3 / AU hosting)
sh src/link/fetch-deps.sh             # Ableton Link SDK (optional: without it, no Link)
sh src/synth/fetch-deps.sh            # Synth Station engine, ~1 GB (optional: without it, that device is silent)
zig build -Doptimize=ReleaseFast      # zig-out/bin/3daw
zig build app -Doptimize=ReleaseFast  # zig-out/3DAW.app
zig build test --summary all          # the full suite
```

Clean-room: Live's behaviour is taken from its manual; nothing is decompiled.

## Licence

3DAW is AGPL-3.0-or-later (see DECISIONS D4). Builds with Ableton Link include Ableton's Link SDK,
GPL-2.0-or-later (D139), which the AGPL build carries under GPL-3.0 terms; its asio networking
library is BSL-1.0. Every third-party component, its pinned version and licence:
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
