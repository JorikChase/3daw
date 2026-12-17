# 3DAW research handoff (for another agent, e.g. Antigravity)

As of 2026-12-17, main is at `04db603` or newer and app build 0.1.742+.

Read this first, then `docs/DECISIONS.md`. That file is **binding**: D1–D184, and newer entries win. After that, open the report you need from `docs/research/INDEX.md`.

## 1. What 3DAW is

3DAW is an open-source DAW, licensed AGPL-3.0-or-later, at github.com/JorikChase/3daw.
- **Layout:** Live-faithful by default (D122).
- **Engine:** Zig 0.16 audio engine on CoreAudio.
- **UI:** a Zig window drawn through WebGPU (Dawn); there is also a wasm web build.
- **Multiplayer:** Rust `libcollab`, using Loro CRDT and iroh.
- **Plug-ins:** VST3/AU through a JUCE shim, and CLAP natively, all sandboxed.
- **Automation:** a built-in MCP server drives the app for automated UI tests (`scripts/usertest_*.py`).

## 2. Build and test (macOS)

```sh
sh scripts/setup.sh                       # installs zig@0.16 etc., builds, installs ~/Applications/3DAW.app
zig build app -Doptimize=ReleaseFast      # zig-out/3DAW.app
perl -e 'alarm 2700; exec @ARGV' zig build test --summary all   # full suite, ~10-45 min; read the "Build Summary" line
```

- **Zig version:** use 0.16 exactly; 0.17 breaks the build.
- **macOS 27:** Zig's bundled libc++ fails against the 27 SDK. `setup.sh` points it at the 26.x Command Line Tools SDK through `tools/macos-sdk-shim/xcrun`. Manual builds need the same environment:
  `PATH="$PWD/tools/macos-sdk-shim:$PATH" TDAW_MACOS_SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`
- **Fresh worktrees:** symlink the git-ignored `src/plugins/deps`, `src/link/deps` and `src/ui/deps` from the main checkout. Without them, tests fail with `FormatUnavailable` or missing fonts.
- **Running the app:** use `--offscreen` (UI driven over MCP) or `--headless --no-audio`, and `--no-plugin-scan`.

## 3. Working rules (from the decisions and the owner)

1. **Clean-room by default.** Never decompile or disassemble binaries. Never bypass licensing or copy protection. Never copy vendors' code, presets or assets.
2. **Black-box interoperability is allowed (D180):** studying formats, saved plug-in state and audio input/output, using legally installed copies.
3. **GPL-3-compatible code may be ported with credit (D183).** Use clean-room for anything with an incompatible licence.
4. **Never commit** personal song, project or artist names, reference images, audio files or project files, or anything in `docs/alchemy/` (private).
5. **Get the owner's OK first** before:
   - creating accounts, tokens or API keys;
   - deploying to any server;
   - downloading app binaries;
   - installing into `~/Library/Audio/Plug-Ins` or `/Applications`;
   - running auval or pluginval.
6. **Don't take over the owner's screen.** Run tests headless or offscreen, or launch with `open -g`.
7. **Keep `docs/DECISIONS.md` append-only.** New decisions are numbered lines that cite what they refine.

## 4. Research map

Each report lives in `docs/research/`. "Status" means what happened to it.

| # | topic | status / what came of it |
|---|---|---|
| R1 | Ableton Live 12 behaviour (clean-room) | built: Live-style default layout (D44, D122) |
| R2 | Audacity codebase audit | wx-free core subset vendored (D39) |
| R3 | Zig real-time engine | built: CoreAudio HAL engine (D7) |
| R4 | Zig window + WebGPU UI | built: Dawn renderer (D40) |
| R5 | Plug-in hosting | built: JUCE shim + CLAP, sandboxed (D41/D42/D46) |
| R6 | Multiplayer (Loro, iroh, presence) | built: Share / Join (D37/D38) |
| R7 | FX suite DSP | built: EQ, dynamics, reverb, shaper (D45) |
| R8 | MCP and automated testing | built: MCP in every process, usertests (D43) |
| R9 | UX motion | decided: "almost no motion" (D36) |
| R10 | File formats and export | built: WAV/MP3 export, `.als` import/export (D20/D47) |
| R11 | Royalty-free sound libraries | Openverse + Freesound plan (D33/D34) |
| R12 | Clay layout library | ideas kept, dependency dropped (D55) |
| R13 | Time-stretch | built: Live's six warp modes |
| R14 | Visual identity and themes | theme system built; looks evolved into D169–D171 |
| R15 | EQ / dynamics vs. the best | boards; EQ v2 built (D67) |
| R16 | Pitch correction + shaper v2 | boards (D56/D67); Tune not built yet |
| R17 | Experimental "3die" theme | built as a look (D64/D73) |
| R18 | Ableton palette, document model, collaboration | `.als` write-back plan (D71/D74/D75/D77) |
| R19 | FL Studio (clean-room) | `.flp` import planned after DAWproject (D71, D181) |
| R20 | Pro Tools | AAF import built; Pro Tools workspace (D68/D69) |
| R21 | Neural pitch detection | survey + experiment on its branch; feeds the ML thread |
| R22 | Liquid glass (first pass) | superseded by R28b |
| R23 | "RCT building" UX study | see report |
| R24 | Web audio tools / web split | see report; owner questions open |
| R25 | Live preferences parity | see report; owner questions open |
| R26 | Smoother, microtonal-safe warp | built: Complex Pro HQ |
| R27 | Undo tree / ops timeline | built: undo history graph, crash recovery |
| R28 / R28b | Frutiger Aero → modern liquid glass | prototype behind `TDAW_AERO_GLASS`; picks pending (see §5) |
| R29 | Free stand-ins for missing premium plug-ins + `.als` swap layer | research done; build pending the owner's go |
| R30 | Best open-source DAWs: what to adopt | decisions D181–D184; build items queued (§6) |
| R31 | Distribution, lyrics, Resolve-style pages | owner questions open (§5) |
| R32 | Multiplayer across versions | **important:** mixed builds can delete data; fix proposed (§5) |

Related non-research docs:
- `docs/plugcheck.md`: read-only plug-in check of Live sets.
- `docs/m3-harvest.md`: black-box harvest of plug-in state (D180).
- `docs/SPEC.md`: the product spec.
- `docs/showcase/`: approved renders.
- `docs/TESTER-PROMPT.md`: install instructions for testers.

## 5. Open questions waiting for the owner

Don't decide these yourself. Ask, then record the answer as a new D-line.

1. **R32 multiplayer versions:**
   - (a) ship a refuse-on-mismatch format handshake now (recommended);
   - (b) whether mixed versions must edit together before the first public release;
   - (c) how far back to support (recommended: the previous release);
   - (d) whether to refuse or allow read-only on a mismatch.

   Until (a) ships, every peer must run the same commit.
2. **R31:**
   - confirm 3DAW never handles money or acts as a distributor;
   - affiliate links: none, or disclosed;
   - a neutral distributor list, or one recommended first;
   - page-bar behaviour and the seven-page split (Sketch / Arrange / Sound / Mix / Master / Lyrics / Release);
   - whether the lyric aligner ships in the app (D182 suggests yes);
   - whether to add SoundCloud upload.
3. **R28b glass:**
   - Frost for floating text panels;
   - Clear + dispersion only for objects;
   - Brutal glass for the default look;
   - Aero sky for the Alien Studio / Greenhouse looks;
   - docked panels stay opaque.
   
   Also needed: a performance pass to reach a 0.5 ms per-panel budget.
4. **Specimen / Alchemy phase 2:**
   - which look is the default;
   - which rack design to build;
   - Athanor C1/C4;
   - logo direction;
   - the order of the next round.
5. **Default look:**
   - palette, logo and icon picks (D169–D171 follow-up);
   - narrower headers for collapsing controls (D167).
6. **R29:**
   - the `.als` swap layer;
   - a mono-exact Wider mode;
   - permission to download the free Surge XT / Wider.
7. **Arrangement UX:** lines marked "(?)" in the owner's private draft spec; the arrangement thread is paused on D154.

## 6. Queued work (start only when the owner says so)

- **Full click-through test:**
  - every workflow done visually by mouse, then again by shortcuts only;
  - run offscreen over MCP, with screenshots and a pass/fail page.
- **ML tools research** (follows R30 and R21; models ship in the app per D182): stem splitting (Demucs), audio-to-MIDI (Basic Pitch), lyric alignment, pitch and tempo detection, mastering helpers. For each, cover:
  - size and speed on M1;
  - licence;
  - native Zig vs. an ONNX / Core ML runtime;
  - build order.
- **R30 build items:**
  - loudness targets at render;
  - tempo detection on import;
  - stem splitting;
  - reference mastering + Auto-EQ (an openDAW port is allowed, AGPL);
  - spectral repair;
  - Clip FX in every layout (D184);
  - DAWproject after `.als` write-back (D181);
  - groove extraction;
  - parity score + headless CLI;
  - chord and scale tools.
- **R31:** Lyrics page (top pick), then the Release page and "Release Kit" export.
- **Other queued items:**
  - workflow presets (D160);
  - Serum 2 full-screen inside Alchemy;
  - EQ max-hold and resonance colouring (D175/D176);
  - the R32 handshake once (1a) is approved.

## 7. All threads (work streams) and where they stand

The work was done by about 95 parallel agent threads. Each used its own `claude/<name>-<hash>` branch, merged into main with `--no-ff`, so `git log --merges --oneline main` is the full history. Nearly everything is merged.

**Unmerged branches with real content**
- `claude/default-look-de9b73`: 3 commits, including "Navbar dropdowns open under their button". Merge it after checking it against main.
- `claude/r14…`, `r15…`, `r16…`, `r17…`, `r18…`, `r19…`, `r20…`, `r21-pitch-ml…`, `r27-undo-tree…`: 1–4 commits each. These are mostly concept boards and experiments; their reports are already on main (see INDEX "Not brought over").

**Threads by area** (merged unless noted)

| area | threads (branch name stems) | state |
|---|---|---|
| Engine, warp, stretch | r3-zig-engine, 3daw-stretch, r26-warp, complexpro-bands | done |
| UI / layout (Live-faithful) | r4-ui-webgpu, live-layout(-2), live-default, layout-leftovers, live-selection, live-gaps, live-measurements, clip-view(-midi), tracks-groups, audio-settings, render-dialog, help-guides (? button + guides), width-sort-report (Width under Pan, plug-in sorting, Report) | done |
| Arrangement editing | arr-edits, arr-moves (D151–D153), alt-drag-dup, 3daw-areas | done; D154 (full mouse/scroll/shortcut parity) **paused** waiting for the owner |
| Looks and themes | r14, theme-experiments-2, 3daw-alien-studio, default-look (D169–D171), r22 / liquid-glass(-2), r28 frutiger-aero, r28b aero-liquid-glass | default look merged except 3 navbar commits; glass is a gated prototype, picks pending |
| Instruments and FX | r7-fx-suite, 3daw-fx, 3daw-eq2, r15-eq-dyn, 3daw-reverb, 3daw-shaper2, r16-tune-shaper, sampler-rack, pattern-library-2, beats-quality, magic-sound / magic-step2 / magic-elevated | done; EQ max-hold / resonance colouring (D175/D176) queued |
| Specimen / Alchemy | specimen-lab-alchemy, alchemy-redesign (phase 2 round 1 merged) | next round waits for the owner's picks |
| MIDI, pitch | 3daw-midi(2), 3daw-pitch, r21-pitch-ml | done; the ML tools thread is queued |
| Plug-ins | r5-plugin-hosting, plugin-freeze-als, als-plugin-export, plugin-check, r29-plugin-standins, m3-harvest-kit | done; the harvest runs on the owner's other Mac; R29 build waits for a go |
| Formats and interchange | r10-formats, r18-ableton, r19-fl, r20-protools, mp3-export, linked-copies-relink, 3daw-playlists | done; DAWproject is next (D181) |
| Render parity with Live | render-parity, render-parity-4/5/6, parity-5-live | rounds 1–6 done; parity projects are private |
| Undo, safety | r27-undo-tree, seed-undo, crash-recovery | done |
| Multiplayer | r6-multiplayer, r32-mp-versions | Share/Join works for identical builds; R32 handshake awaits a go |
| MCP / testing / tooling | r8-mcp-testing, 3daw-ux-audit, ab-pass, f2-clash, 3daw-console, web-catchup, r24-web-split, app-package, link-sdk, link-nudge | done |
| Research only | r1, r2, r9, r11, r12, r13, r23, r25, r30, r31 | reports on main |

## 8. Known issues

- `--offscreen` used to freeze while the display was asleep. Alchemy phase 2 fixed this; confirm `src/ui/vsync.zig` behaves before relying on it.
- Timing-sensitive tests can flake under load: `view_test`'s 200-track frame, and the solo Link test, which now checks for jumps rather than corrections.
- The newest packaged GitHub release is old (v0.1.555). New releases need the owner's signing key, so testers build from source (Option B in `docs/TESTER-PROMPT.md`).
- Plug-in tests are skipped on machines with no plug-ins installed (21 skips is normal).
