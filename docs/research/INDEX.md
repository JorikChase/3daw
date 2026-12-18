# Research index

One line per report: topic · key findings · the decisions it fed (`docs/DECISIONS.md`). Concept boards are in `design/concepts/`; their PNG renders are in `design/concepts/renders/`.

| report | topic | key findings | fed |
|---|---|---|---|
| [R1](R1-ableton-study.md) | Ableton Live 12 behaviour and layout (clean-room) | One window with a fixed topology: control bar, browser, Session/Arrangement main view, Detail view. Scenes, follow actions, keys documented from manuals and observation | D44 |
| [R2](R2-audacity-audit.md) | Audacity codebase audit | Fork the core libraries, not the app. Nearly everything pulls in wxBase through the string libs, so vendor a whitelisted, wx-free subset plus the codecs | D39 |
| [R3](R3-zig-engine.md) | Zig real-time audio engine | Zig 0.16 drives CoreAudio directly: one HAL IOProc on a private aggregate device, hand-written bindings, no C/C++ glue. Windows path sketched | D7, A3 (engine in Zig, confirmed) |
| [R4](R4-ui-webgpu.md) | UI stack: Zig window + WebGPU | Zig owns the native window (CAMetalLayer, transparency). Dawn and wgpu-native both hold 120 fps on 8.5k clips. Instanced SDF quads + glyph atlas; retained tree, immediate output | D40 |
| [R5](R5-plugin-hosting.md) | Plugin hosting | VST3 and AU through a 26-function C ABI over JUCE 9's headless module. CLAP is native, with no JUCE code. Scanning runs out of process; a crashing plugin moves to its own process | D41, D42, D46 |
| [R6](R6-multiplayer.md) | Multiplayer: CRDT, presence, iroh, media sync | Loro for the project document: movable list and tree, local undo, presence. iroh 1.x QUIC with relays; blobs for media | D37, D38, A5, A11 |
| [R7](R7-fx-suite.md) | FX suite DSP, shapers, racks | Every device is a Zig node with a flat typed parameter list that racks, macros, modulation, automation, MCP and the CRDT all address. EQ / dynamics / delay / shaper specs | D45, A7, A9 |
| [R8](R8-mcp-testing.md) | MCP, SDK and automated testing | MCP inside every process on its own I/O thread, draining into the UI once per frame. Streamable HTTP; localhost open with Host/Origin checks. Golden-audio thresholds | D43, A8 |
| [R9](R9-ux-motion.md) | UX and motion | Pro audio UIs win by instant, pointer-bound feedback and density, not animation. Motion tokens proposed; superseded by "almost none" | D36, A5, A9, A10 |
| [R10](R10-formats.md) | File formats and export | Live 12's audio, stem and MIDI export matrix (WAV/AIFF/FLAC 16/24/32, MP3 320, dither). `.als` is gzipped XML, readable for interop | D20, D47 (export scope) |
| [R11](R11-sound-libraries.md) | Royalty-free sound libraries and licences | Ship Openverse (no key) and Freesound (OAuth2 + PKCE for downloads). Keep licence and author per sound; credits file on export | D33, D34, A12 |
| [R12](R12-clay.md) | Clay as the layout layer | Clay v0.14 works from Zig through a small binding and drives our renderer. The ideas are worth keeping (two-pass sizing, floating, scroll) but not the dependency | D55 |
| [R13](R13-stretch.md) | Clip time-stretch and pitch-shift | Three algorithms behind six Live-compatible modes (phase vocoder, beats, re-pitch), a marker map from source frames to content ticks, an onset-anchored frame grid | M4 stretch (implementation) |
| [Pro-R 2 notes](reverb-pro-r2.md) | Pro-R 2-style algorithmic reverb | Feature notes from manuals: no ER level or auto-gain control; distance and character shape early reflections; post-EQ compensation | D61 (flagship reverb) |
| [R14](R14-identity.md) | Visual identity, design language, theme system | Survey of FabFilter, Kilohearts, Bitwig, Goodhertz and others. Theme format with geometry, frames, materials, control and data styles. Three distinct looks (Terminal, Field, Console). Renderer needs: plot, rect SDF v2, arc | D58, D59, D64, D76, A43 |
| [R15](R15-eq-dynamics.md) | EQ, compressor, limiter, multiband vs. the best | Our DSP is correct and cheap; the weak part is what you see and touch. Two board alternatives per tool; full editor areas with a compact rack summary | D67 |
| [R16](R16-tune-shaper.md) | Production pitch correction (D56) and shaper v2 | Survey of pitch-correction techniques (sources in `R16-sources/`). Tune Lens / Workbench and shaper Focus / Stack boards | D67, D56 follow-up |
| [R17](R17-3die-theme.md) | The experimental 3die theme | 3die.fr, *The Age of Data*, Blade Runner 2049 screen graphics, Ikeda. Six palettes, an original 5×7 dot face, specimen-map HUD, orb launcher, raw data drawing; mapped onto the R14 format | D64, D73, D79 |
| [R18](R18-ableton.md) | Ableton Live 12: layout, palette, document model, collaboration | Live's area topology and measured palette ladder (theme files read as data), `.als` document model and write-back plan | D71, D74, D75, D77 |
| [R19](R19-fl-studio.md) | FL Studio: layout, palette, document model (clean-room) | Channel rack, playlist and patterns topology. `.flp` event stream for import; patterns become linked clips | D69, D71 |
| [R20](R20-pro-tools.md) | Pro Tools: layout, palette, document model, interchange | Edit + Mix windows, playlists, edit modes. AAF as the interchange path | D68, D69, D71 |
| [R21](R21-pitch-ml.md) | Neural / SOTA pitch algorithms, efficiency, "the Freenet thing" | Neural detector, voicing and resynthesis surveys with costs (`R21/`); what transfers from Freenet's routing. Experiment in `experiments/R21-pitch-ml/` on its branch (not merged) | D72, A49 |
| [R26](R26-warp.md) | Smoother, microtonal-safe warp | Survey of stretch methods and licences (`R26/survey.md`). Damage comes from frequency resolution, not a 12-TET grid. Prototype `hq`: two-resolution PGHI PV (8192 below ~1.9 kHz, anchored only at low-band attacks). A/B in `docs/tests/r26-warp/`: 19-TET chord 0/66 partials lost vs 5, max 0.9 vs 8.7 cents; worse on vibrato voice | — (proposes a Complex Pro HQ mode) |
| [R27](R27-undo-tree.md) | Undo tree and operations timeline for the whole project (forks, crash recovery, merge) | Store changes, not projects: an op DAG over the collab schema with exact inverses and content-addressed checkpoints keeps all 1128 steps of the D119 "large" project in 857 KiB (today's 200-step backup: 222 MiB; D124's 30 steps: 36.5 MiB). Record 61 µs, undo 15 µs p50 / 1.6 ms p95, any jump 1.7 ms p50, forks +30 KiB, merge 6 ms, all verified exact. Prototype in `experiments/R27-undo-tree/` | D127 (proposes revising D124) |
| [R29](R29-plugin-standins.md) | Free/open-source and native stand-ins for the missing premium plug-ins, and an `.als` swap layer that keeps the original device | Only 15 % of 1,675 plug-in uses store their full settings in Live's XML (Wider, Ozone Vintage Limiter/Clarity/modules); 82 % keep them only in the opaque state. Swap layer on the D130 kept device + a clean-room "harvest" through the plug-ins' own parameter API; build Wider mode, shaper gaps, a Resonance device, multiband v2 | none yet |
| [R30](R30-open-source-daws.md) | Best open-source DAWs and editors: what 3DAW should adopt | "Soundcraft" is SoundCraft (MIT/Apache Rust clean-room Pro Tools with MCP). openDAW (AGPL, same licence) has reusable DAWproject, Matchering, Auto-EQ, grooves, ONNX tasks; Ardour 9 Region FX and Loudness Assistant; Audacity repair tools. Top 10 with effort and licence route | open (Q1–Q5) |
| [R31](R31-distribution-lyrics-pages.md) | Music distribution, lyrics services and Resolve-style pages from idea to release | No consumer distributor (RouteNote, DistroKid, TuneCore, CD Baby …) has a public upload API; B2B APIs (LabelGrid from $139/mo, Revelator) make 3DAW the label of record. Recommend a distributor-neutral Release page + Release Kit export and browser hand-off, never touching money. Lyrics reach Spotify via Musixmatch; in-app editor with tap-sync and on-device alignment (Demucs + Apache-2.0 Qwen3-ForcedAligner), LRC/TTML export. Pages = D160 presets in pipeline order on an optional page bar: Sketch · Arrange · Sound · Mix · Master · Lyrics · Release | — (questions open) |
| [R32](R32-multiplayer-versions.md) | Multiplayer between different 3DAW versions | By code reading (not yet run): an older peer treats newer fields, enums and entities as invalid and its repair syncs to everyone, so an old guest can delete a new host's tracks. Gate first: a CAPS frame with a schema hash before any data moves. Then schema exchange so unknown data is kept, unknown-device placeholders, append-only format rules, and an old-vs-new test across two worktrees | — (questions open) |
| [R33](R33-ml-tools.md) | ML tools to ship (stems, audio-to-MIDI, drums, lyric alignment, beat/key, mastering, repair, similarity) and how to run them | Core set with clean licences: htdemucs (MIT), beat_this (MIT), Basic Pitch (Apache), Qwen3-ForcedAligner (Apache), CLAP (Apache), DeepFilterNet3 (MIT/Apache); mastering, key and declick are DSP. Measured on an M1: htdemucs 108 s CPU / 35 s GPU per 3-min song, Basic Pitch 3.7 s; onsets from the drums stem halve the median timing error vs the mix. Runtime: tiny models in Zig, large ones through ONNX Runtime (+ Core ML EP, onnxruntime-web). Budget ≈ 255 MB core, ≈ 0.6–0.85 GB with the aligner. Build order: runtime → beats → stems → drum microtiming. Scripts in `R33/` | — (questions open) |

## Concept boards

| board(s) | source / build | render |
|---|---|---|
| `R14-look-terminal.html`, `R14-look-field.html`, `R14-look-console.html`, `R14-looks-compare.html` | `python3 design/concepts/src/build_looks.py [--render]` | `renders/R14-look-*.png`, `renders/R14-looks-compare.png` |
| `R14-themes.html` | `python3 design/concepts/src/build.py` | `renders/R14-themes.png` |
| `R15-{eq,comp,limiter,multiband}-{a,b}.html` | `python3 design/concepts/R15-src/build.py` | `renders/R15-*.png` |
| `R16-tune-lens.html`, `R16-tune-workbench.html`, `R16-shaper-focus.html`, `R16-shaper-stack.html` | hand-written (shared `r16-base.css`) | `renders/R16-*.png` |
| `R17-index.html`, `R17-elements.html`, `R17-dataviz.html`, `R17-panels.html` | `python3 design/concepts/src/build_r17.py` | `renders/R17-*.png` |
| `R18-live12-workspace.html` | hand-written | `renders/R18-live12-workspace.png` |
| `R19-fl-workspace.html` | `python3 design/concepts/src/build_r19.py` | `renders/R19-fl-workspace.png` |
| `R20-protools-workspace.html` | hand-written | `renders/R20-protools-workspace.png` |

Render every board: `python3 -I design/concepts/src/render_boards.py` (headless Chrome).

## Not brought over

- R14's revision-2 boards (Raw / Signal / Instrument) and revision-1 boards (Lumen / Prism / Overprint): superseded; they are in git history on `claude/r14-identity-a985cd`.
- R20's `design/presets/pro-tools.zon` and R21's `experiments/R21-pitch-ml/`: code and experiments, not research docs; main's own presets supersede the former.
