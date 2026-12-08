# Patterns + Playlist and Edit + Mix (wave 3 workspace presets)

D60/D64/D70: two more workspace presets on the D27 area tree, neutral names in the UI, our own
clean-room drawing (D2/D6) after R19 (FL Studio, branch `claude/r19-fl-studio-ed8eed`) and R20
(Pro Tools, branch `claude/r20-pro-tools-b238ff`), plus A53/A54. Each is a workspace tab
(`design/presets/patterns-playlist.zon`, `design/presets/edit-mix.zon`), works in every look
(they draw from theme tokens; Console/Terminal/Field/Minimal/3die skin the strips and tabs) and
is driven over MCP like everything else (`workspace_switch`, `ui_get_tree`, `ui_click`, `ui_key`).

Code: `src/ui/pattern_ui.zig` (step sequencer, pattern list), `src/ui/edit_ui.zig` (edit modes,
clip gain line, edit tools bar, Min:Sec ruler, clip list, window configurations), the mixer in
`src/ui/editors_ui.zig` (insert slots + vertical fader). Tests: `src/ui/fl_pt_test.zig`.

## Screenshots (1440 × 900 at 2×, over MCP)

| | Classic | Console |
|---|---|---|
| Patterns + Playlist | ![](fl-pt/classic-patterns-playlist.png) | ![](fl-pt/console-patterns-playlist.png) |
| … with the mixer (F9) | ![](fl-pt/classic-patterns-playlist-mixer.png) | ![](fl-pt/console-patterns-playlist-mixer.png) |
| Edit + Mix: Edit | ![](fl-pt/classic-edit-mix-edit.png) | ![](fl-pt/console-edit-mix-edit.png) |
| Edit + Mix: Mix (⌘=) | ![](fl-pt/classic-edit-mix-mix.png) | ![](fl-pt/console-edit-mix-mix.png) |

## Patterns + Playlist (FL-style, R19 §2, A53)

Layout (R19 §2.2, the commonly seen layout, UNVERIFIED sizes scaled to 1440 × 900): control bar;
left column 220 pt with the **browser** and the **pattern list**; the **playlist** (our
arrangement: free lanes, any clip) fills the rest; the piano roll / devices docked below,
collapsed to its strip; the **channel rack** (step sequencer) floats over the playlist's upper
left; the **mixer** opens floating over the lower half (D68 floating areas).

| Key | Action |
|---|---|
| F5 | focus the playlist |
| F6 | show / hide the channel rack |
| F7 | piano roll (focus the detail area as clip editor) |
| F9 | show / hide the mixer |
| ⌥F8 | browser column |
| ⌘⇧M | maximise the playlist (FL's Enter toggles maximise; Enter stays Return here) |
| Shift+Space | command palette (D80) |

- **Step sequencer on any MIDI clip (A53).** Rows are keys (the keys the clip uses plus a drum
  set: C1 kick, D1 snare, F♯1 closed hat, A♯1 open hat), columns are 16th steps over the clip
  (up to 64). A click toggles a one-step note. It edits the piano roll's clip, else the selected
  MIDI clip, else the selected track's first MIDI clip — so it works in every preset.
- **Patterns = linked MIDI clips (D69; "FL patterns import as linked clips").** The pattern list
  shows one row per MIDI content (link group) with its instance count; click picks it for the
  step sequencer, double-click opens it in the piano roll, drag onto a MIDI lane places a
  **linked instance** (edit one, edit all). Step edits in any instance show in all of them.
- **Mixer with inserts.** Each strip now has insert slots (the track's devices; click shows the
  device in the rack, `+` opens ⌘K on Devices), a vertical fader (drag; double-click = 0 dB) and
  its meter, besides mute/solo, pan and the gain bar.

## Edit + Mix (Pro Tools-style, R20 §1, A54)

Layout: control bar; an **edit tools** bar (edit mode chips, grid readout, clip-gain toggle,
window configurations 1–5); a **Min:Sec ruler** above the tracks sharing their time axis; the
tracks (Edit window) or the **mixer** (Mix window) in the main area, swapped with **⌘=** like
Pro Tools' two windows; the **Clip List** on the right (⌘⌥L); MIDI/devices docked below,
collapsed.

- **Edit modes per track (A54).** Grid snaps (today's behaviour; ⌘ frees), **Slip** is free (⌘
  snaps — Pro Tools' Cmd swap), **Shuffle** ripples on that track only: deleting a clip closes
  the gap, trimming a clip's end moves the later clips, a moved clip butts against its nearest
  neighbour. F1 Shuffle, F2 Slip, F4 Grid set the selected track (else the default); the chips
  do the same. This workspace starts in Slip (R20 `editing.edit_mode`); each workspace keeps its
  own default.
- **Clip gain line (A54 envelope).** A line on every audio clip (−36…+12 dB over the clip body):
  drag it = static clip gain, ⌘-click adds a breakpoint, drag a breakpoint, double-click removes
  it (double-click the line = 0 dB). Shown when the workspace's `arrangement/clip_gain_line`
  section is on, or the toolbar toggle.
- **Clip List.** Every audio and MIDI clip (name, track, length); click selects and reveals,
  double-click zooms to it, drag onto a lane duplicates it there as a linked instance.
- **Window configurations.** Numbered snapshots of this workspace tab's area tree and sizes:
  Ctrl+⇧1–3 / Shift-click a toolbar number stores, Ctrl+1–3 / click recalls (Pro Tools uses the
  keypad: `. n /` store, `. n *` recall — no keypad mapping here yet).

## Both

- The workspace tab strip keeps the active tab and as many others as fit at the window width;
  the rest sit behind a **+N** chip that opens the workspace menu (all five shipped presets
  do not fit at 1440 pt next to Share/Join).
- New editors are choosable in any area (area menu, ⌘K "Area: show …", `area_set`): Step
  sequencer, Patterns, Clip list, Edit tools, Min:Sec ruler. MCP ids: `step_seq.cell.<key>.<step>`,
  `patterns.item.<k>`, `clip_list.item.<clip>`, `edit_tools.mode.<grid|slip|shuffle>`,
  `edit_tools.clip_gain`, `edit_tools.window.<n>`, `arrangement.clip.<id>.gain`,
  `arrangement.gain_point.<id>`, `mixer.track.<id>`.

## Gaps

**Patterns + Playlist**
- FL's patterns are multi-channel (one pattern holds notes for many channels); ours are one MIDI
  content per track (R19 §2.5 model ladder B). The channel rack's rows are keys of one clip, not
  instrument channels; FL's per-channel row strip (LED, pan, vol, insert box) is not there.
- No PAT/SONG transport mode, no pattern selector in the control bar, no "Split by channel",
  no graph editor lanes (velocity/pan per step), no swing, no step length other than 16ths.
- Mixer inserts are the track's own strip (Track Mode, R19 §2.5): no free insert grid, no N→1
  channel routing, no 500 inserts, no insert→insert sends.
- FL tool keys (P B D T S C E Z Y) and Enter = maximise are not bound; F-keys need fn on Mac
  laptops.
- No FL palette (step.odd/even/on tokens, LCD readouts) — the look comes from the active theme.

**Edit + Mix**
- No Spot mode (F3), no Relative Grid, no Snap-to-Grid overlay, no nudge, no Smart Tool zones, no
  edit vs timeline selection, no Separate/Heal/Consolidate (R20 §1.5).
- Shuffle: no cross-track ripple, grouped tracks do not follow (A54 says grouped tracks follow),
  no Shuffle Lock; trims ripple on release.
- Only Min:Sec added; no Timecode/Samples rulers, no marker/tempo/meter rulers (needs the tempo
  map and markers, R20 G2), no track list / group list panes, no Universe.
- Mix window: inserts A–E only as slots of our devices; no sends A–J rows, I/O, automation mode,
  VCA/folder strips, narrow mode, EQ curve section.
- Clip gain: no info badge, no nudge, no render, no convert-to-volume-automation; MIDI clips have
  no gain line.
- Window configurations are kept for the session only (not in prefs), and store layout + sizes,
  not zoom/heights per memory location; no keypad bindings.
- No R20 palette applied (the preset's look comes from the active theme).
