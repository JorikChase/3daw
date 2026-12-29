# Overnight work, 2026-12-28

Three threads, at most, run at once. Each has its own worktree and branch. The integrator merges a
branch only after its report checks out and the capped suite passes on the merged main.

**When a choice is unclear:** build the recommended option and carry on. If an alternative is
worth seeing, keep it on its own branch named `<topic>-alt-<name>` with screenshots. Write each
judgment call in the thread's report under "Choices I made" (what, why, how to switch).
Never write judgment calls as D-lines.

| Thread | Area | Order of work |
|---|---|---|
| T1 Timeline tools (D192) | `src/core`, `src/engine`, `shaper_ui`, `automation_ui`, new timeline row files | blocks → rows → audio after the tools → rows for EQ, compressor, plug-ins → handle on selected audio |
| T2 Interface (D191, D193, D196) | `layout_look_ui`, themes, params and number controls, workspaces | value reset/copy → any look per panel → palettes → workflow presets → UX click-through and design guide |
| T3 Synth station (D194, D195) | new synth engine bridge, instrument panel files | engine comparison → embed the engine → modular panel → several UIs → HUD look → sound presets |
| Then (D197) | per item | dropouts, R30/R33/R35 build items in ranked order, given to whichever thread finishes |

Shared files (`view.zig`, `root.zig`, `project.zig`, `server.zig`): small hunks, commit often, merge
`main` before each report.

## Open-source feature queue (D197)

R30/R33/R35 checked against `src/` on 2026-12-28 by searching for each feature. Short, high-value items come first.

| # | Feature | Solved well in | 3DAW today | Goes to |
|---|---|---|---|---|
| 0 | Audio dropouts during playback on a big set (28 logged in one evening) | n/a | cause unknown | first free thread |
| 1 | Loudness assistant: measure, then one-click gain to a target on Main | Ardour | LUFS target only when rendering | T2 |
| 2 | EQ peak hold and resonance colouring (D175/D176) | Ardour's analyser | missing | T2 |
| 3 | Find a loop's tempo on import | Audacity, Zrythm | missing | T1 |
| 4 | Groove from MIDI or audio, per clip | openDAW | project groove only | T1 |
| 5 | Reference mastering and Auto-EQ | openDAW | missing | T3 |
| 6 | Song sections list that moves whole parts | Ardour | range moves only | T1 |
| 7 | Chord track, chord builder, rescale | Helio, Zrythm | scale and chord stamps | T2 |
| 8 | DAWproject import and export (D181) | Bitwig spec, openDAW | missing | T3 |
| 9 | Clip FX (D184) | Ardour | missing | T1 |
| 10 | Spectral selection, noise reduction, click removal | Audacity | view only | T3 |
| 11 | MIDI learn for controllers | most DAWs | none found | T2 |

Not tonight: stem splitting (needs a large model download that is not approved).

## Results

Filled in as branches land.

### Merge 1: interface steps 1-2 and the Synth Station's first part (ea92f54)

Suite on merged main: 118/118 steps, 1193 of 1214 tests passed, 21 skipped.

| | Works now | Report |
|---|---|---|
| Values (D193) | double-click resets, Cmd/Ctrl+C copies, Cmd/Ctrl+V pastes, Return or a digit types | [interface](tests/interface/report.md) |
| Panel looks (D196) | each panel can have its own look and its own colours, saved with the layout | same |
| Synth Station (D194) | Surge XT 1.4.1's engine, basic panel, 46 original presets | [synth station](tests/synth-station/report.md) |
| Fixed on the way | very short notes could hang on any instrument; instrument looks hid the key/scale row in the Live layout | |

Open: the presets were measured, not listened to. The Synth Station's knobs do not follow D193 yet
(next synth step). Building with the engine needs `src/synth/fetch-deps.sh` once (about 1 GB);
without it 3DAW builds and the device stays silent.

### Merge 2: timeline rows and curves, palettes and presets, the synth's patch view (05b10a9)

Suite on merged main: 118/118 steps, 1239 of 1260 tests passed, 21 skipped.

| | Works now | Report |
|---|---|---|
| Timeline tools (D192, D198) | a row of blocks per tool; drawn points, LFO, envelope, random, presets, splines; several points at once; own curves | [timeline tools](tests/timeline-tools/report.md) |
| Palettes (D195, D196) | live preview on hover, colours apart from the look, own palette from three colours, undo in the sheet | [interface](tests/interface/report.md) |
| Workflow presets | Production, Mixing, Mastering, Sound design, Recording, Editing | same |
| Synth Station (D194, D195) | Page, Patch and Play designs, cables, up to 8 own layouts, D193 values | [synth station](tests/synth-station/report.md) |

The Link test "alone, Play starts at once" failed now and then because it compared positions while a
drift correction was running. It lets the correction land first now, with the same tolerance; eight
repeats passed.

### Merge 3: Vantage HUD look and the waveform after the tools (761810e)

Suite on merged main: 118/118 steps, 1245 of 1266 tests passed, 21 skipped. The run before it had one
failure, the plug-in scanner's "quiet scan" test: a one-second limit missed while other builds were
running. Five repeats and the full rerun passed; the test is unchanged.

| | Works now | Report |
|---|---|---|
| Vantage HUD (D195, D196) | an original near-future look for the app or any panel; Layouts > Motion (On, Calm, Off) | [study](ux/hud-look-study.md), [pictures](tests/hud-look/) |
| Waveform after the tools (D192) | clips drawn as they sound after the shaper tools, the original as an outline; Option-O | [report](tests/timeline-tools/heard/report.md) |

Limits: the waveform leaves out EQ, compressors and plug-ins, and is not in the web version, on frozen
tracks or on take lanes. The HUD look was not tried with colour-blind viewers.

### Merge 4: interface pass, the known list (1a65bee)

Suite on merged main: 118/118 steps, 1247/1268 tests passed, 21 skipped.

Menus, the command palette, the shortcut list and tooltips are mostly filled over their glass. Labels on
coloured fills hold 4.5:1. The compressor's Key button, the monitor switch's "Auto", the mixer's volume
number and the dividers over a maximised area are fixed ([report](tests/interface/report.md)).

Open: dialogs still have see-through glass; the new HUD look was not checked in the app with these changes.

### Merge 5: rows for any parameter, LFO editors, interface pass, dropout fix (cc5b696, 474c759)

Suite on merged main: 118/118 steps, 1273 of 1294 tests passed, 21 skipped. User tests on the app built
from it (0.1.874): timeline tools 32/32, handle 11/11, parameter rows 14/14, waveform after the tools 7/7, synth station 24/24.

| | Works now | Report |
|---|---|---|
| Timeline steps 4 and 5 (D192) | rows of blocks for EQ, compressor, mixer and plug-in parameters; a handle on selected audio | [timeline tools](tests/timeline-tools/report.md) |
| Synth Station (D194, D198) | step and drawn LFO editors | [synth station](tests/synth-station/report.md) |
| Interface pass (D195, D196) | the six workflow presets walked by mouse and keys; clearer missing plug-ins dialog | [report](tests/interface/report.md), [design guide](ux/design-guide.md) |
| Dropouts | the next 6 s of song audio stay in memory; stretched clips get ready early; offer of a larger buffer | [measurements](perf/2026-12-dropouts.md) |

The run before had one failure, the Link test "alone, Play starts at once" again. The cause was the test:
it pressed Play in the same moment as it switched Link on, while Link was still resetting its session, and
other Link programs on the network joined in. It now lets the reset happen, waits for the hand-over and
skips when it is not alone. The tolerance is the same: no failure in 637 repeats (254 of them skipped,
run side by side on purpose).

Open:

- Parameter rows were not tried with a real plug-in. The handle works on one track, and its volume only
  turns down.
- The branch's click-through run passed 228 of 230 (interface 37/37). Keys only: recording pan automation
  shows no pan lane (also before this work; app or script, not known), and the workspace step of the script
  expects the old menu order.
- Synth Station: scene button B is cut off in a narrow big editor. HUD look: the dot on a lit device tab is
  hard to see. Recording preset at 1024 x 640: only one whole track above Main.
- `usertest_timeline_*.py` always run `zig-out/bin/3daw` and ignore `--bin`: rebuild it first.
- The dropout fix was measured without a sound device; the sampler, synth and plug-ins are not covered.
