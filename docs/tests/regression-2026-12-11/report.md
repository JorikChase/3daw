# Regression pass 2026-12-11 (main 471b83c)

Branch `claude/regression-2026-12-11`, cut from main `471b83c`. That main includes everything merged since 2026-12-10: Complex Pro HQ per band, MP3 export, D115 F-keys, D116 starter tracks, the audio and MIDI Clip View, the D117 Live layout and its leftovers, themes, the D109/D123 Liquid Glass switch and slider, the pattern library, D118 arrangement edits, D119 crash recovery, D121 tracks and groups, Beats quality, and the D122 Live default.

**Result:** after the script updates and fixes below, all 24 user tests pass (**688/688 checks**). That count includes the new exploratory pass (12/12) and live_layout and live_default, which now run against old builds. The capped `zig build test --summary all` passes: 101/101 steps succeeded, 920/935 tests passed and 15 were skipped.

Setup:
- Every test ran against a ReleaseFast build of this branch, launched with `--no-audio --no-plugin-scan`, a scratch HOME and dialogs on the MCP stub.
- The "first run" column used main's own ReleaseFast binary (`86dbc53`; its `src/` is identical to `471b83c`), before any change.
- live_layout ran with `--before` = main at `27a2711`, the build before the live-layout branch. live_default ran with `--old-bin` = main at `9021e49`, the build before D122.
- Both old builds were made in temporary worktrees, which were removed afterwards.

## Every user test

"Committed" is the count in `docs/tests/<part>/results.json` on main, from when that part was written. "(stopped)" means the script stopped at a step that no longer exists in the default layout, so the count covers only the checks before it.

| Script | Committed | First run on main | After |
|---|---|---|---|
| `usertest_arr_edits.py` | 25/25 | 25/25 | 25/25 |
| `usertest_beats.py` | 45/45 | 3/4 (stopped) | 45/45 |
| `usertest_clip_view.py` | 30/30 | 1/2 (stopped) | 30/30 |
| `usertest_clip_view_midi.py` | 28/28 | 22/28 | 28/28 |
| `usertest_complexpro-bands.py` | 16/16 | 3/4 (stopped) | 16/16 |
| `usertest_f2_clash.py` | 25/25 | 23/25 | 25/25 |
| `usertest_live_gaps.py` | 44/44 | 10/11 (stopped) | 44/44 |
| `usertest_live_layout.py` | 29/29 | did not run (needs `--before`) | 29/29 |
| `usertest_live_selection.py` | 29/29 | 28/29 | 30/30 |
| `usertest_magic_building.py` | 19/19 | 19/19 | 19/19 |
| `usertest_mp3-export.py` | 22/22 | 22/22 | 22/22 |
| `usertest_pattern_library.py` | 21/21 | 21/21 | 21/21 |
| `usertest_radial.py` | 14/14 | 6/8 (stopped) | 14/14 |
| `usertest_recording.py` | 19/19 | 19/19 | 19/19 |
| `usertest_render.py` | 29/29 | 29/29 | 29/29 |
| `usertest_sampler_rack.py` | 18/18 | 6/14 | 18/18 |
| `usertest_magic_sound.py` | 24/24 | 24/24 | 24/24 |
| `usertest_magic_step2.py` | 37/37 | 37/37 | 37/37 |
| `usertest_crash_recovery.py` | 49/49 | 49/49 | 49/49 |
| `usertest_layout_leftovers.py` | 34/34 | 34/34 | 34/34 |
| `usertest_live_default.py` | 33/33 | 28/29 (no `--old-bin`) | 33/33 |
| `usertest_live_layout2.py` | 44/44 | 42/44 | 44/44 |
| `usertest_tracks_groups.py` | 41/41 | 41/41 | 41/41 |
| `usertest_regression_explore.py` (new) | – | – | 12/12 |

Not run:
- **`usertest_app_package.py`** builds and signs `.app` bundles twice (`zig build app`, release N and N+1), which is too heavy for this pass. Not run.
- **`usertest_inspector.py`** needs the separate iori API checkout (`--iori`). Not run.

The outputs of this run are in scratch only. The committed `docs/tests/<part>/` outputs are unchanged, apart from the new `explore/` folder.

## Regressions found and fixed

1. **An offline render could click like the metronome on every beat.** This is a real bug, but it predates the merges: an uninitialised field that shows up only when reused memory happens to hold "on".
   - **Cause:** `Renderer.create` allocates with `gpa.create` and sets every field by hand except `metro`. A fresh offline renderer therefore started with whatever the reused heap memory held, and if that read as "on", the click (1760 Hz on downbeats, 1320 Hz on beats) went into the file.
   - **Affected paths:** `render_offline`, freeze, bounce and the other `Offline` renders.
   - **How it showed:** live_selection's loop A/B (⌘D copies against a looped clip) differed by up to −9.6 dBFS. The project state was identical and the extra signal was exactly the metronome.
   - **Fix:** `r.metro = .{}` in `create` (`src/engine/render.zig`).
   - **Test:** `src/engine/tests.zig` "offline render: a fresh renderer starts with the metronome off". It builds the renderer from 0xFF-filled memory and checks the stored byte, because Debug fills new memory with 0xAA, which reads as "off". It also checks that a whole offline render of an empty song is digital silence.
   - **Extra coverage, written while chasing it:**
     - a graph test: a looped unwarped clip compiles to one plain copy per pass, at 1, 2, 4, 5 and 8 passes;
     - an export test: a looped clip renders bit-identical to plain copies, at 2, 4, 5 and 8 passes, with 4 workers.
   - **Correction:** my interim note blamed 5 or more loop passes. That came from probes that left extra clips on the track; looping is correct at every pass count.

2. **⌘D, ⌘Z, ⌘D did nothing; the next ⌘Z then took the original clip too.**
   - **Cause:** since ⌘D selects its copies, an undo deleted the selected clip and left nothing selected, so the next ⌘D was a no-op.
   - **Fix:** the view remembers what a ⌘D copied. When ⌘Z takes the copies away, it selects the originals again, as Live's undo restores the selection (`arrsel.copiesGone`, called from the view's deleted-selection cleanup).
   - **Test:** `src/ui/live_workflow_test.zig` "⌘D, ⌘Z, ⌘D: the undo hands the selection back to the original, the next ⌘D copies it again".

3. **MCP scroll-into-view put clips under the track headers (D117).**
   - **Cause:** `ui_click`, `ui_drag` and `ui_hover` on a clip scrolled it into the arrangement's rect. Since D117 that rect includes the header column on the right of the lanes, so a clip far along the timeline landed under the headers. The call then failed with NotVisible (complexpro-bands, case 4: a clip at beat 110 ended at x = 1330, while the lanes end at x = 1156).
   - **Fix:** clips are checked and scrolled against the lanes' rect (`App.targetPoint`).
   - **Test:** covered by complexpro-bands (16/16). It only affects the MCP test path, not the mouse.

The six conflicted merges were reviewed with `git show --remerge-diff`: palette `86dbc53`, areas_view and states_ui `c5fea80`, view `cf8c709`, ctx_menu and collab schema/lib.rs `9886005`, and engine/render `92c17c6`. Every resolution keeps both sides, and nothing was lost. The Zig and Rust collab kind lists agree (22 kinds, `transient` and `locator`). The `.choice` menu stays a list.

## Script updates (intended behaviour changed, not regressions)

Each script was moved to the new behaviour, not the other way round:
- **D122 default, Live's clip grammar:** a click in a clip's body sets the insert marker; the title strip selects. Scripts that selected a clip with a click in its centre left the Clip View and clip bar on the previous clip. New helper `usertest_lib.select_clip` (a title-strip click), used in beats, clip_view, clip_view_midi, complexpro-bands and live_gaps.
- **D117 headers on the right:** the header's centre is now the I/O column, whose controls take the click. New helper `usertest_lib.select_track` (a click on the name), used in sampler_rack and the explore script. radial now presses on the track's name for the track menu.
- **⌘? lists the shortcuts of the panel under the pointer:** f2_clash now hovers over the lanes first; its pointer had ended up over the headers.
- **The old flow's clip-bar loop buttons** exist only in 3DAW Default now (and at ≥ 1180 pt), so clip_view_midi's A path runs there; the piano roll opens with a double-click. Its B path makes the short Live-layout bottom area taller to reach the CC lane, then restores it.
- **Layout leftovers in the browser:** `browser.sort` became `browser.column.name`, and Add tag opens a menu of collections. live_layout2 picks Favorites from that menu.
- **D117 shows the I/O column by default,** and ⌘⌥I hides it. live_layout checks that ⌘⌥I toggles it, under either id.
- **live_selection** now undoes until only the original clip is left, and checks that took 3 steps, one per ⌘D.

## Exploratory pass (`docs/tests/regression-2026-12-11/explore/`)

The pass starts fresh in the default workspace and covers:
- Arrange + Session with no tab strip;
- `project_new`;
- two audio clips;
- warp on (Complex, with loop);
- a double-click on the title opens the Clip View with its sample editor;
- a click on Drums, ⇧-click on Bass and ⌘G group both into one group;
- a WAV render plus an MP3 at 192 kbps beside it (valid header);
- save, then ⌘O through the dialog stub reopens the same song with the group kept.

12/12 checks passed.

## Left open (findings)

- **Main docked at the bottom hides a row from MCP scroll-into-view.** With the bottom area made taller, a track row can sit behind the docked Main row. `targetPoint` counts it as on screen, because it lies inside the arrangement's rect. clip_view_midi works around it by restoring the bottom area's height. The fix is to treat the docked Main row like the header column.
- **The old flow's clip-bar loop buttons need 1180 pt.** In the Live layout the bottom area is narrower, so they never show; the Clip View's Clip box has the same controls.
- **`usertest_app_package.py` and `usertest_inspector.py` were not run** (see above).
- **Crash reports tonight (`~/Library/Logs/DiagnosticReports`, `3daw-2026-12-11-*`):**
  - **Five are expected:** crash_recovery crashes the app on purpose (`test_hooks.hit` in `app.Long.work` and `recovery_ctl.answer`, plus the paired reports in the same seconds).
  - **Three are real SIGSEGVs inside Dawn's Metal backend, during a frame, about 17 s after launch:**
    - 01:33 in `Queue::SubmitPendingCommandBuffer`, while the disk was full;
    - 02:10 in `QueueBase::WriteBuffer` → `CopyFromStagingToBuffer`;
    - 02:25 in `RenderEncoderBase::SetBindGroup` → `SyncScopeUsageTracker`.
  - None of my runs lost its app at those times, and each usertest's own crash check passed. Other sessions were running 3DAW instances at the same time, so I can't say whose these were. The renderer under GPU or memory pressure (many windows at once) is worth a look.
- **Plughost `.ips` reports** from the sandbox test are expected and were ignored.
