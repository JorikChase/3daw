# End-to-end MCP regression suite

`tests/e2e/` launches the **real app** in a window, drives it over its built-in MCP server (D13)
the way an agent or a user would, and checks the results three ways: the UI tree
(`ui_get_tree`), screenshots (pixel goldens), and offline renders (`render_offline`). It covers
what the unit tests can't: features wired together across engine, UI, MCP and file formats.

It is **opt-in**. It is not part of `zig build test`, because it needs a GUI session and an audio
device.

## Run it

```bash
zig build e2e
```
```bash
zig build e2e -- --only palette,session_view
```
```bash
python3 -I tests/e2e/run.py --exe zig-out/bin/3daw --list
```

`zig build e2e` builds the app and runs `tests/e2e/run.py --exe <that build>`. Everything after
`--` is passed through.

| Flag | Meaning |
|---|---|
| `--only a,b` / `--skip a,b` | case names or tags (`ui`, `edit`, `session`, `formats`, `devices`, `orbs`, `pixels`, `audio`) |
| `--list` | list the cases with their caps and tags |
| `--out DIR` | report folder (default `zig-out/e2e/<timestamp>/`) |
| `--port N` | MCP port to ask for (default: a free port; the app's own default is 7480). The suite always uses the port the app **prints**, because it falls back to another port when the requested one is taken. |
| `--no-audio` | start the app with `--no-audio`. The transport does not run without a device, so playback cases are **skipped** and reported as skipped. |
| `--update-goldens` | rewrite `tests/e2e/goldens/` from this run (after an intended visual change) |
| `--cap-scale 2` | multiply every time cap (slow machines) |
| `--size WxH` | window size (goldens are for the default 1440x900 and skip otherwise) |

**Needs:**
- macOS with a logged-in GUI session (the window and WebGPU screenshots);
- `src/ui/deps` (Dawn, fonts: `scripts/setup.sh`);
- `python3` (standard library only);
- an audio output device for the playback cases.

The Main track is muted at −60 dB in every case, so nothing is heard. Offline renders unmute
Main only while the transport is stopped.

**Exit code:** 0 when every selected case passed. Skipped cases and known issues do not fail
the run.

## What it covers

| Case | What it checks |
|---|---|
| `smoke` | MCP answers; tree schema `3daw.ui-tree/1`; unique ids; edits land in `project_get`; tool errors come back as errors |
| `looks_layouts` | every workspace layout (`workspace_list`) × every look (`ui_theme_list`, 16): <br>• the switch lands, and exactly one tab is selected <br>• no visible node is outside the window <br>• **looks never move or remove a node** (the `ui_theme_set` contract) <br>• going back to the first layout gives the same ids and bounds (nothing stale) |
| `palette` | Shift+Space opens the palette (and does not start playback). <br>• typing filters it; Enter runs "New track" <br>• "Theme: Console" switches the look <br>• ⌘K is an alias <br>• a nonsense query gives no results <br>• Escape closes it, and Space is transport again |
| `context_menus` | right-click menus in **list** and **radial** style: <br>• the items, with Customize <br>• list items form a column, radial items form a ring <br>• an item runs (adds a track) <br>• Escape closes <br>• menus open on the browser, the device panel and a track row |
| `takes_comping` | `takes_add_loop` makes take lanes (playlists plus tree rows). <br>• comp a range onto the main lane <br>• `clip_set_lane` <br>• hide/show lanes <br>• flatten, then undo |
| `automation_draw` | volume lane with points and shapes, breakpoint nodes in the UI, `replace_from/to`, undo. <br>• **An offline render follows the curve** (0 → 1 is audible) |
| `automation_record` | arm in latch mode, play, drag a track gain slider up and down. Points are recorded, follow the drag, and move forward in song time. *(audio)* |
| `session_view` | the slot grid and scene buttons in the Session editor. <br>• clip launch, quantised scene launch, stop all <br>• **live capture into the arrangement** <br>• back to arrangement *(audio)* |
| `session_capture_offline` | `session_capture_spans` places clips at the span starts; one undo removes them |
| `als_roundtrip` | `.als` export: report counts, gzipped Live XML. <br>• open it again: tempo, track names and order, clip starts and lengths, gain/pan/mute, EQ <br>• **null test of the renders**, residual ≤ −60 dBFS <br>• a second export gives the same counts |
| `aaf_roundtrip` | AAF export **embedded and linked**: compound-file signature, fades and clip gain in the report. <br>• import: tracks, clips sample-exact, fades, clip gain <br>• **null test vs the original**, ≤ −60 dBFS |
| `analysis_devices` | scope, correlation, spectrum, loudness and width: <br>• readings at the silence floor when stopped <br>• **signal while playing** <br>• silence again after stop *(audio)* |
| `alien_orbs` | Alien Studio brings its look. <br>• one sample orb per media, with length, centroid and transients that fit the sound <br>• a new import adds an orb <br>• organism Grow and Motion <br>• leaving restores Classic |
| `die_orb_launcher` | 3die only: <br>• the dots mirror the top results on a ring around the hub <br>• ←/→ walk the ring <br>• Enter, click, and drag from the hub all run the dot |
| `goldens` | pixel goldens for arrangement, session, mixer, palette and context menu in **Classic** and **Console** (10 screens) |

Each case starts from a new empty project in its own folder, with the Classic look, the
`3daw_default` layout and list menus.

## Robustness

- **Every step has a time cap.** Each MCP call's socket timeout is the time left in its step
  (`with ctx.step(name, cap)`), so a hung app can never block past the cap. Each case also has an
  overall cap.
- **Restart on death or hang.** Before each case the runner checks that the app is alive and
  answers `status_get` within 10 s; otherwise it kills it (process group) and relaunches.
  - A case whose app died is reported as `app died`, with the tail of the app's log.
  - A step over its cap is reported as `timeout`, and the app is relaunched for the next case.
  - The suite always continues.
- **No plug-in scan.** Every app is launched with `--no-plugin-scan`. A scan child loads every
  installed plug-in, and some (Melodyne) pop modal dialogs on the user's screen. No case loads a
  plug-in today. A case that needs one must load it explicitly: use our own CLAP/VST3 builds
  (`zig build fxplug`) or Surge XT, **never Melodyne or any Celemony/ARA plug-in**.
- **Isolation.** The app runs with `HOME`, `--prefs`, `TMPDIR` and the project folder all in a
  temp folder. It never reads or writes the user's workspaces, plug-in cache, sessions or
  libraries.
- **No online-only or cloud files.**
  - All media is synthesised by the suite into the run folder.
  - `.als` and AAF fixtures are the suite's own exports.
  - `harness.guard_path()` refuses any path outside the run folder, any path under
    `~/Library/Mobile Documents` or `~/Library/CloudStorage`, and any file with the macOS
    `SF_DATALESS` flag (an iCloud/File Provider placeholder whose bytes are not on disk), so a
    case can never trigger a cloud download.
  - The palette's "Online sounds" scope is never used.
- **Waiting.** Frames land asynchronously, so cases poll the tree (`ctx.wait_tree`) with a cap;
  there are no fixed sleeps except where audio must play for a known time.

## Pixel goldens

`tests/e2e/goldens/<look>/<screen>.png` are stored **720 px wide**, resized with `sips`. That
keeps them small in git and tolerant of sub-pixel text anti-aliasing.

- A pixel differs when any channel moves by more than **24/255**. A screen fails when more than
  **0.6 %** of its unmasked pixels differ. Per-screen arguments in `common.golden()` override this.
- **Masked:**
  - the position clock, transport status, meters (transport and track) and the playhead;
  - analysis displays;
  - the CPU readout, which has no node (right edge − 260 pt);
  - **installed plug-in rows** in the browser (`value.section == "plugin"`). They come from the
    machine-wide scan cache and differ per machine.
- A failing screen attaches the 720 px candidate and a diff image to the report (differing
  pixels in pink, masks in blue).
- **Measured:** 0.00 % on every screen across fresh launches. Classic vs Console of the same
  screen differ by 85–88 %, so the threshold has plenty of headroom.
- **After an intended visual change:**
  ```bash
  zig build e2e -- --only goldens --update-goldens
  ```
  Review the PNG diff in git before committing. Goldens are per platform and per window size;
  the case skips at other sizes.

## The report

`<out>/report.md` has:
- a table of cases with status, checks and time;
- **known issues** (recorded, not failing);
- the failed checks with their details;
- steps that used over half their cap;
- links to artifacts.

`<out>/report.json` has the same data plus per-tool call counts and mean/max latency. Artifacts
are 720 px screenshots, golden diffs, and the exported `.als`/`.aaf` and rendered WAV files.

## Known issues the suite records (not failures)

- **Analysis devices: the "no signal" hint never comes back.** `live` means "the tap has frames"
  (`src/dsp/analysis.zig:225`). With an audio device the engine taps silence while stopped, so
  after the first cycle the hint ("no signal · play audio through this track") is never drawn
  again, even when stopped. The suite judges signal by the readings instead, and lists this under
  Known issues. When it is fixed, the check turns into a normal pass.

- **`project_new` / `project_open` keep the previous playhead.** A new project starts wherever
  the last one stopped, so playback can start past every clip. Every case's setup locates to 0;
  the first case that inherits a non-zero playhead records it under Known issues.

## Adding a case

```python
# tests/e2e/cases/<area>.py
from cases import case
from cases import common as C
import harness as H

@case("my_feature", cap=60, tags=("ui",), order=70)
def my_feature(ctx):
    """One line shown in the report"""
    d = C.demo_song(ctx)                        # synthesised media, 2 tracks
    with ctx.step("do the thing", cap=20):
        ctx.m.call("some_tool", arg=1)          # raises ToolError on isError
        t = ctx.wait_tree(lambda t: H.visible(H.find(t, "some.node")), "node shows")
        ctx.check(H.state(t, "some.node", "checked"), "it is checked")
    ctx.needs_audio()                           # skip from here on under --no-audio
    ctx.play(settle=0.3)
```

**Helpers:**
- `ctx.render(start, end, name)` is an offline render through an audible Main; it returns the samples.
- `C.small_shot` attaches a 720 px screenshot.
- `C.golden` compares with a golden.
- `ctx.known_issue` records behaviour that is expected but not there yet.
- `H.read_wav`, `H.peak_db` and `H.rms_db` read and measure audio.

The UI tree is a flat `nodes` list (`id`, `parent`, `role`, `name`, `bounds [x,y,w,h]`, `states`,
`value`, `actions`).
