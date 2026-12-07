# R20 — Pro Tools: layout architecture, design palette, document model, interchange

Research thread for D60/D64/D66. Status: **research only, nothing decided** (Jorik unavailable;
options and open questions in §9). Date 2026-12-07, against `main` at e9621cf.

Deliverables:
- this document;
- `design/presets/pro-tools.zon`: the "Edit + Mix" workspace preset, edit-model defaults, key map and
  palette (proposal; also a draft preset schema for R18/R19);
- `design/concepts/R20-protools-workspace.html`: a board with the two workspaces drawn in our area
  model, the palette and the gap map;
- `experiments/R20-pro-tools/`: a Session Info as Text reader (`ptinfo.py`) with tests.

**Clean-room (D2/D25/D66).** Sources are Avid's public PDFs (Reference Guide 2024.10 and 2025.10,
Shortcuts Guide 2024.10), Avid "What's New" pages, press reviews, open specs (AMWA AAF, ITU ADM,
EBU BWF) and open-source projects that read the files Pro Tools writes for its users. `.ptx` is
encrypted. We do not decrypt it, and we do not read, port or link code that does. That rules out
`ptformat` and Ardour's "Import PT Session" (§4.6). The palette gives **roles** Avid names in words.
Every hex and pixel value in it was chosen in this repo; Avid publishes neither.

Citation keys:
- **RG** = Pro Tools Reference Guide, 2024.10 (https://resources.avid.com/SupportFiles/PT/Pro_Tools_Reference_Guide_2024.10.pdf). Printed page numbers.
- **RG25** = the 2025.10 edition (…/Pro_Tools_Reference_Guide_2025.10.pdf).
- **SC** = Shortcuts Guide 2024.10 (…/Pro_Tools_Shortcuts_2024.10.pdf).
- Other sources are given inline as URLs.

---

## 0. Summary

Pro Tools is an **editor first**. Its document is a set of tracks. Each track has playlists, and each playlist holds clips, fades and clip gain. Volume and pan automation and the mixer (inserts A–J, sends A–J, buses, VCAs, folders) hang off the tracks. All of it is shown in two windows that are almost never on screen together. 3DAW today is Live-shaped: an arrangement, a device chain and a mixer. It has none of Pro Tools' editing grammar.

**Biggest editing-model gaps.** None of the following exist in `src/core/project.zig` today.

1. **Playlists and comping.** There are no alternate playlists, no lanes, no takes, no ratings, and no "copy selection to target playlist".
2. **Edit modes.** Shuffle, Slip, Spot and Grid (absolute and relative) are missing, as are nudge, and Snap-to-Grid used as an overlay on another mode.
3. **Time selection as the main object.** There are no separate edit and timeline selections, no Separate / Heal / Trim-to-selection / Consolidate commands, and no Smart Tool zones. There is no command that splits a clip.
4. **Clip gain as an envelope.** We have a static `gain_db` only. Pro Tools has a pre-insert breakpoint line from −144 to +36 dB, with info badge, nudge, render, and "convert to volume automation".
5. **Fades as objects.** Our fades are only per-clip in/out lengths with three shapes. Pro Tools has crossfades between clips (pre, centred or post), linked and unlinked in/out curves, Equal Power vs Equal Gain, seven preset curves plus editable Standard and S-curves, batch fades and auto-fades.
6. **Markers and memory locations.** There are no markers at all, and no tempo or meter map (one `tempo_bpm`). Pro Tools has five marker rulers, track markers, up to 32,000 memory locations that also store zoom, heights and window configuration, and tempo/meter/key/chord rulers.
7. **Mixer topology.** We have no VCAs, no buses or I/O paths, no folder tracks beyond "group", no aux-as-track, and no master per output path. We do have 12 sends with pre/post, which is enough for A–J.
8. **Automation modes.** Off/Read/Touch/Latch/Touch-Latch/Write/Trim, Preview, Capture and coalescing are missing. We draw automation but do not *write* it from controls in modes yet. D51 asks for touch/latch.

**Interchange route (recommendation, for the grill).**
- **Pro Tools → 3DAW.** Use **AAF**, plus **Session Info as Text**, plus **MIDI**, read together and matched by clip name and position.
  - AAF gives media, clip offsets, static clip gain, and volume/pan automation.
  - The text gives markers, clip mute, comments, plug-in names, inactive/hidden state and fade spans.
  - MIDI gives notes, the tempo/meter map and markers.
- **3DAW → Pro Tools.** Write **AAF** (linked BWF with handles) carrying clip gain, volume/pan automation and Avid-style markers. Add BWF stems with `bext` TimeReference, SMF type 1, and ADM BWF for Atmos.
- **Plug-ins, sends, routing and comps never cross.** They go as a human-readable "session notes" sidecar, or as printed stems.
- **Optional bridge.** A user-run PTSL helper can automate exports on the Pro Tools side. Avid's SDK terms are unclear for AGPL distribution, so it should stay a separate script (§4.5).

**Layout gaps.**
- **The area model.** Full Blender split/join, editor-per-area and workspace tabs are not built yet. M5 has fixed areas only (`docs/m5/layout.md`). A two-workspace toggle (Edit ⇄ Mix on one key) needs the tabs.
- **Track-header columns.** The Pro Tools Edit window puts I/O, inserts, sends and comments as columns beside each track header. That is a new arrangement-header feature.
- **New editors.** The clip list, track/group lists, Universe overview, memory-locations list, I/O setup and big counter are all new editor types.
- **Window configurations.** Numbered layout snapshots are needed.
- **Key map and focus.** A per-preset key map with a Commands keyboard-focus mode is needed, plus an F-key tool bar.

---

## 1. Layout architecture

### 1.1 Windows

Pro Tools has two main windows, **Edit** and **Mix**. **Cmd+=** toggles them, and each normally fills the screen [RG p.223–226]. Everything else floats:

- MIDI Editor (Ctrl+=). It can also dock at the bottom of Edit.
- Score Editor (Opt+Ctrl+=)
- MIDI Event List (Opt+=)
- Transport (Cmd+keypad 1)
- Big Counter (Cmd+keypad 3)
- Automation (Cmd+keypad 4)
- Memory Locations (Cmd+keypad 5)
- Session Setup (Cmd+2)
- Workspace browser (Opt+I)
- Window Configurations list (Cmd+Opt+J)
- I/O Setup
- Clip Effects editor
- ARA editors (Melodyne and others)
- Sketch (since 2023.9)
- Plug-in windows

One bottom dock in Edit is shared by the MIDI Editor, Clip Effects and the ARA editor. Only one of them shows at a time [RG p.233, 1174].

**Window Configurations.** A session holds up to 99. Each stores the window layout and/or the display settings of Edit, Mix, the MIDI Editor, Score and Transport. On the keypad, `. n /` stores a configuration and `. n *` recalls it. A recall has one level of undo [RG p.243–246].

### 1.2 Edit window (top → bottom, left → right)

| Zone | Contents | Ref |
|---|---|---|
| **Toolbar** | Edit modes (Shuffle/Slip/Spot/Grid). Tools: Zoomer, Trim, Selector, Grabber, Scrubber, Pencil, Smart Tool bracket. Main and sub counters, cursor location/value, Start/End/Length. Status: data online, delay compensation, tasks, freeze, solo/mute indicators. Grid and Nudge selectors. Optional: zoom, transport, MIDI, sync, Link, quantize, output meters. Blocks reorder with Cmd-drag. Presets Minimal and All. | RG p.226–231 |
| **Universe** (optional, Opt+7) | Whole-session overview: clips drawn as coloured lines, a frame marks the visible area. Aux, master and VCA tracks are blank. | RG p.824–827 |
| **Rulers** | Timebase rulers: Bars\|Beats, Min:Sec, Timecode, Timecode 2, Feet+Frames, Samples. Conductor rulers: Markers 1–5, Tempo (with editor), Meter, Key, Chords. Reorder by dragging names; Opt-click a name to hide it. The **Main Time Scale** drives counters and the Grid/Nudge units. | RG p.1050–1056, 1083–1086 |
| **Left column** | **Tracks list** (show/hide, reorder) above the **Groups list** (a–z ids). Collapsible. | RG p.309, 349–352 |
| **Track area** | Each track has a header with fixed controls: name, playlist selector, record, TrackInput, solo, mute, view selector, height, freeze, timebase, Elastic Audio, voice, automation mode. **View columns** follow the header: Comments, Mic Preamps, Instruments, **Inserts A–E / F–J**, **Sends A–E / F–J**, **I/O** (in/out selectors, volume/peak readout with pop-up fader, pan with pop-up slider), Object, Real-Time Properties, Track Color, Marker Controls, Collaboration. After the columns comes the timeline playlist, with automation and controller lanes and playlist lanes below it. | RG p.270–279, 299–308 |
| **Right column** | **Clip list**: sort, filter, search, keyboard focus. Detachable. | RG p.381–400 |
| **Bottom dock** | MIDI Editor, Clip Effects, or an ARA editor. One at a time. | RG p.233 |

**Track heights.** Micro, Mini, Small, Medium, Large, Jumbo, Extreme, Fit To Window [RG p.307–308].
- At Mini and Micro only Rec, Solo and Mute show. The playlist, timebase, height and view menus merge into one selector.
- The clip gain line shows from Small upward [RG25 p.1226].
- Ctrl+Up/Down steps the height. Cmd-drag resizes continuously, Opt applies to all tracks, Opt+Shift to the selected ones.
- **Avid publishes no pixel values.** The preset's `track_heights_pt` are our own.

**Track views.**
- Audio: Blocks, Playlists, Analysis, Warp, Waveform, Volume, Volume Trim, Mute, Pan, sends, plug-in parameters.
- MIDI: Blocks, Clips, Notes, Velocity, CCs and others.
- Basic folder: Overview.
- Routing folder: Overview plus automation.
- Ctrl+− toggles Waveform⇄Volume [RG p.299–306].

### 1.3 Mix window

A full-window console with the Tracks and Groups lists on the left. View sections:
- Mic Preamps, Instruments, HEAT
- Inserts A–E and F–J
- Sends A–E and F–J
- EQ Curve
- Meters & Faders
- Comments
- Delay Compensation
- Object

The I/O block is always shown: input, output, automation mode and group id [RG p.278, 290, 1307–1312].

- Fader maximum is +12 dB. Pan runs from <100 to 100>; it is a knob in Mix and a pop-up slider in the Edit columns.
- **Narrow Mix** is Cmd+Opt+M. Wide meters are Cmd+Opt+Ctrl-click.
- Avid's text does not give the strip's top-to-bottom order. The order in the preset (inserts → sends → I/O → automation → group → pan → buttons → fader/meter → name → colour → comments) is the common reading of public screenshots, and is marked as unverified there.

### 1.4 Track types

| Type | Notes | Ref |
|---|---|---|
| Audio | Mono, stereo, multichannel up to 9.1.6, Ambisonics up to 7th order (2023.6) | RG p.263 |
| Aux Input | Returns, submixes, bounce destination | RG p.262 |
| Master Fader | One per output path or bus; volume, trim and plug-ins only | RG p.262 |
| VCA Master | No audio, I/O, inserts or sends; controls a mix group's faders. Coalesce writes its automation into the members. | RG p.262, 1302, 1472–1479 |
| MIDI / Instrument | Instrument = MIDI + audio in one strip | RG p.262 |
| Folder: Basic / Routing (2020.3) | Basic = organisation only. Routing = an aux that contains tracks. Older versions turn routing folders into auxes. | RG p.340–345 |
| Video | Edit window only | RG p.263 |
| Click | Not a type: an aux with the Click II plug-in at Mini height | RG p.671 |

### 1.5 Editing grammar

- **Edit modes** [RG p.776–779]:
  - F1 **Shuffle**: ripple; clips butt together. Shuffle Lock is Cmd-click.
  - F2 **Slip**: free placement.
  - F3 **Spot**: a dialog asks for a time, or uses the original or user time stamp.
  - F4 **Grid**: Absolute or Relative.
  - Backtick cycles the modes. Holding Cmd swaps Slip⇄Grid during a drag. **Snap to Grid** can overlay any other mode (Shift-click Grid).
  - The grid value follows the Main Time Scale. A "Clips/Markers" grid option exists. Edit/tool mode keyboard lock is Ctrl+Shift+T.
- **Tools** [RG p.780–806]:
  - F5 Zoomer.
  - F6 Trim: standard, TCE (time-stretch), Scrub, Loop.
  - F7 Selector.
  - F8 Grabber: Time, Separation, Object.
  - F9 Scrubber.
  - F10 Pencil.
  - **Smart Tool**: F6+F7 or F7+F8. Esc cycles the tools.
- **Smart Tool zones** inside a clip [RG p.799–802]. Upper half, middle = Selector. Lower half, middle = Grabber. Near an edge = Trim. Top corners = fade in/out. Bottom of a clip boundary = crossfade. Over a fade at mid-height = adjust the fade curve.
- **Selections.** Edit selection and timeline selection can be linked (Shift+/). Track selection and edit selection can be linked (Shift+T). Tab to Transients is Cmd+Opt+Tab [RG p.807–829].
- **Nudge.** Keypad +/− nudges the clip. Shift+ +/− nudges the boundaries and keeps the audio in place. Ctrl+ +/− nudges the contents. With modifiers it nudges selection edges. Nudging automation adds anchor points [RG p.838–840].
- **Clip commands** (SC):
  - Separate: Cmd+E, or B with Commands focus.
  - Heal: Cmd+H. Consolidate: Opt+Shift+3. Duplicate: Cmd+D. Repeat: Opt+R.
  - Trim to selection: Cmd+T. Strip Silence: Cmd+U. Mute: Cmd+M. Lock: Cmd+L.
  - Fades dialog: Cmd+F. Crossfade with the default: Cmd+Ctrl+F.
  - Loop: Cmd+Opt+L. Clip group: Cmd+Opt+G.
- **Keyboard focus** (exactly one is active) [RG p.26–27]:
  - **Commands**: single keys A trim start, S trim end, D fade in, G fade out, F crossfade, B separate, Z undo, N insertion follows playback, comma/period nudge, − toggle view.
  - **Clip list**: type-ahead.
  - **Groups list**: a–z toggles groups. It is always on in Mix.
  - Cmd+Opt+1/2/3 switch between them. A yellow outline marks the focused toolbar.
- **Numeric keypad modes**: Classic, Transport and Shuttle. Memory locations are recalled with `. n .` [RG p.28–30].

### 1.6 Playlists and comping [RG p.870–898]

- **Each track has playlists.** Every track has a main playlist and any number of alternates, named `Kick.01`, `Kick.02`, and so on.
  - New playlist: Ctrl+\\. Duplicate: Cmd+Ctrl+\\.
  - Shift+Up/Down switches playlists.
  - "Delete unused" cannot be undone.
- **Playlists view.** Alternates are shown as **lanes** under the main playlist, with an empty bottom lane for new material.
  - Range edits apply to every shown lane.
  - Shift+S solos a lane, which is the only way to hear an alternate.
  - Lanes can be filtered by **clip rating** (1–5).
- **Target playlist (2018).** The main playlist is the default target.
  - Copy selection to target: Opt+Shift+Up. Move it: Opt+Shift+T.
  - Copy selection to a new playlist: Opt+Shift+Down.
  - Cycle the selection's material through the playlists: Cmd+Shift+Up/Down. This works even in Waveform view.
  - Edit groups keep targets in sync across tracks.
  - Loop recording can create playlists automatically.
- **MIDI and Instrument playlists and comping** arrived around 2024.10 (Sound on Sound only; unverified).
- Clip groups are not allowed in Playlists view.

### 1.7 Clip gain, fades, clip groups, Elastic Audio

- **Clip gain** [RG p.1164–1170, 1455–1456]:
  - Pre-insert, from −144 to +36 dB.
  - Static, or dynamic as a breakpoint line.
  - The **Clip Gain Info** badge sits at the lower-left of the clip (fader icon + dB). Its menu has bypass, clear, render and show line.
  - Shortcuts: Ctrl+Shift+Up/Down nudges, Ctrl+Shift+E adds a breakpoint, Ctrl+Shift+B clears.
  - It converts to and from volume automation.
- **Fades** [RG p.847–869]:
  - Crossfade placement: Pre, Centred or Post.
  - Shapes: Standard and S-curve (both editable), plus seven fixed presets.
  - Slope: Equal Power or Equal Gain. Crossfade link: Equal Power, Equal Gain, or None (unlinked).
  - Also: presets, batch fades, auto-fades.
- **Clip groups** [RG p.1143–1147]:
  - Containers over adjacent tracks.
  - Trim affects only the boundary.
  - They export as `.rgrp`, a proprietary format we avoid.
- **Clip loop** (Cmd+Opt+L): an icon on each iteration. Automation is not looped.
- **Clip Effects** (since 12.6) [RG p.1173–1187]: a channel-strip EQ, filter and dynamics chain per clip. Full editing in Studio and Ultimate.
- **Elastic Audio**:
  - Track-based, with algorithms Polyphonic, Rhythmic, Monophonic, Varispeed and X-Form (rendered).
  - Analysis and Warp views: event markers are grey, warp markers are thick lines with a triangle at the base, and out-of-range sections turn red [RG25 Warp view].
  - Our M4 warp (`Warp`, `WarpMarker`) covers the data side.

### 1.8 Mapping onto 3DAW's area model (D27)

Legend: ✅ exists · ◐ partly · ❌ missing.

| Pro Tools element | 3DAW today | Status | What the "Edit + Mix" preset needs |
|---|---|---|---|
| Two full-screen windows toggled by one key | Fixed M5 layout (arrangement + bottom area) | ❌ | Workspace tabs (D27) plus a **toggle group** so one key cycles Edit ⇄ Mix and keeps each workspace's state |
| Floating windows (MIDI, Memory Locations, Big Counter, Transport, I/O Setup) | – | ❌ | "Floating area": an area shown as an overlay window. It needs a D26 decision, since overlays are glass, and D54 covers plug-in editors only. |
| Toolbar with mode/tool/counter blocks | Control bar (transport) | ◐ | A `toolbar` editor whose blocks can be reordered. Edit-mode and tool chips. Counters following the main timebase. Grid/nudge selectors. |
| Universe overview | – | ❌ | A `universe` editor: a read-only minimap of all lanes with a viewport frame. Cheap, since it uses existing peaks. |
| Rulers: several timebases, five marker rulers, tempo/meter/key/chord | One bar ruler | ❌ | Multi-ruler stack, a main-timebase choice, marker rulers. Needs model data: markers and a tempo map. |
| Tracks list + Groups list | – | ❌ | `track_list` editor (show/hide, order) and `group_list` editor (edit/mix groups a–z). Needs a model: track `hidden` and groups. |
| Clip list | Browser (files and sounds) | ◐ | A `clip_list` editor listing project clips and media (whole-file vs sub-clip), with type-ahead focus |
| Track header with fixed controls | Header: name, mute, solo, arm, colour | ◐ | Playlist selector, TrackInput, view selector, height selector, automation mode selector, timebase |
| **Header columns** (I/O, inserts A–J, sends A–J, comments) | – | ❌ | Configurable header columns in the arrangement editor. Inserts and sends are compact plates bound to `Device` and `Send`. The pop-up fader and pan reuse the mixer widgets. |
| Track heights (8 steps + fit) | Free drag, Option+wheel | ◐ | Named height steps, Ctrl+Up/Down, fit-to-window, plus the rule for which controls show at each step |
| Track views (waveform / volume / clip gain / automation / playlists) | Clip lane + automation lanes | ◐ | A per-track **view selector** that switches what the main lane shows. Playlists view = lanes (§3). |
| Mix window strip | `mixer_ui.zig` strips | ◐ | Insert/send slot plates, I/O block, automation-mode selector, group id, narrow mode, VCA and folder strips, EQ-curve section |
| Bottom dock: MIDI / Clip FX / ARA | Bottom area: devices / piano roll | ✅◐ | Already a bottom area with editor chips. Add a clip-FX editor and a pitch editor (Tune) tab. |
| Score editor | – | ❌ | Out of scope for now (open question). |
| Window configurations | – | ❌ | Numbered layout snapshots, per user or saved in the project |
| Keyboard focus model (Commands / Clip list / Groups) | Tab focus walk (M5) | ❌ | Per-preset key map with **focus modes**. Single-key commands only while "Commands" focus is on. |
| Numeric keypad transport and memory locations | – | ❌ | Key map modes (`numpad_transport`). Marker recall `. n .` |
| ⌘K palette (D32/D50) | ✅ | ✅ | Every Pro Tools-style command becomes a palette action first; the key map only binds them. |

**Area-model conclusion.** Most of the work is in **editors and model features**, not area mechanics. The preset itself is easy once D27 workspace tabs exist. The non-trivial new UI pieces are:
- arrangement header columns,
- a toolbar editor,
- a multi-ruler stack,
- lists (tracks, groups, clips, memory locations),
- a floating-area mode,
- a key map with focus modes.

---

## 2. Design palette (D64): roles → tokens

Pro Tools 2020.11 introduced a **Dark** theme as the default. The older light-grey look is now "Classic" [Production Expert, https://www.production-expert.com/home-page/pro-tools-2020-11-released; RG25 p.139].
- 2021.6 added live theme switching and **UI Customization**: per-element brightness and saturation, presets, and Quick Presets 1–5.
- 2021.10 added **High Contrast UI** [RG25 p.287–296; What's New 2021.6 pp.17–18].
- Reviewers describe the Dark look as flat matte icons on dark grey, with high contrast and punchy state colours (https://bedroomproducersblog.com/2020/11/13/pro-tools-carbon/).

Avid's own customisation sections map cleanly onto our token classes. That suggests our theme format (R14 §5.2) can express a Pro Tools-style theme without new machinery.

| Avid UI Customization section | Our token / class |
|---|---|
| General: text/line colour, background, toolbar brightness | `text.*`, `bg.app`, `surface.*`, `area.header` |
| Tracks: name + header brightness/saturation **per track type** (audio, aux, instrument, MIDI, master, VCA, video, basic folder, routing folder, inactive) | `track.header[<type>]` qualifiers (R14 per-class qualifiers). New: a **track-type tint**. |
| Clips: waveform brightness, background brightness | `waveform.*`, `clip.body` |
| Grids: brightness with Grid mode on and off | `line.grid` + **new** `line.grid.active` |
| Marker lines: colour, brightness | **new** `marker.line` |
| Automation view: waveform dim, line, background | `automation`, plus a waveform dim factor |
| Analysis/Warp view | `warp.*` |
| Folder tracks: inserts and I/O drawn grey | `track.header[folder]` |

**State colours.** These are Avid's words; values are ours, in the preset palette.

| Role | Pro Tools colour (role) | Token in preset | Value (ours) |
|---|---|---|---|
| Solo (button and session indicator) | yellow | `state.solo` | `#f0c94a` |
| Mute | orange | `state.mute` | `#f08a3c` |
| Record arm / recording | red, flashing / solid | `state.record` | `#e5484d` (static: D36) |
| Punch (TrackPunch) | blue | `state.record.punch` | `#4f86f7` |
| Input monitoring (TrackInput) | green | `state.input` | `#5fc46a` |
| Automation Read | green | `auto.read` | `#5fc46a` |
| Automation write modes (Touch, Latch, Touch/Latch, Write) | red; white-on-red while writing | `auto.write` | `#e5484d` |
| Trim | yellow (faders turn yellow, yellow breakpoints) | `auto.trim` | `#f0c94a` |
| Parameter has automation (view text) | orange | `auto.has_data` | `#f08a3c` |
| Bypassed insert / partly bypassed | blue / purple | `state.bypass`, `.partial` | `#4f86f7` / `#9a6cf0` |
| Pre-fader send | blue | `send.pre` | `#4f86f7` |
| Timeline selection markers / record-armed | blue / red | `selection.timeline`, `.armed` | `#5a8dee` / `#e5484d` |
| Markers (default) | amber | `marker.default` | `#f2b233` |
| Tempo / meter ruler events | green / yellow | `ruler.tempo_event`, `ruler.meter_event` | `#5fc46a` / `#f0c94a` |
| Playlist selector: has alternates / target ≠ main | blue / orange | `playlist.*` | `#4f86f7` / `#f08a3c` |
| Offline clip | light blue, italic name | `clip.offline` | `#7fb5d6` |
| Focused toolbar or list | yellow outline | `focus.ring` | `#f0c94a` |
| Meter: 0 dBFS mark; internal >0 dB; output clip | green; yellow; red | `meter.*` | see preset |

Sources for the table: RG25 pp.139–141, 259, 286–296, 703, 864–865, 893, 1150, 1226, and the automation chapter; Production Expert on automation (https://www.production-expert.com/production-expert-1/everything-you-need-to-know-about-pro-tools-automation).

**Colour model.**
- The Color Palette window has **96 colours** [RG25 p.370].
- Default *track* colouring can be None, Tracks/MIDI Channels, Tracks/MIDI Devices, Groups, or Track Type.
- Default *clip* colouring adds **Track Color**, Marker Locations, and Clip List Color. A clip can therefore follow its track or keep its own colour [RG25 p.140–141].
- Track colour shows as a vertical bar left of the Edit header, a horizontal band under the name in Mix, and bars in the lists. "Apply to channel strip" tints whole strips, with its own saturation and brightness.

We already have `clipColors` (16). The preset proposes 16 hues × 6 tints = 96 swatches, and **clip colour = track colour** by default. That differs from 3DAW Default, which uses rainbow waveforms (D28). D28/D49 let a preset choose the clip-colour view, so the user can still pick rainbow.

**Meters.**
- Pro Tools offers about 17 meter types, with **Digital VU** as the default. Each type has a "colour break" high and low that moves the zone boundaries [RG25 pp.164–166].
- Clip LED: red means clipped at a converter or fixed-point output; yellow means above 0 dBFS on a floating-point bus, a warning only.
- We have one meter ramp. The preset adds the two clip roles and per-type breaks. Meter types are an open item for R15.

**Type.**
- Avid does not name the face. Counters were LCD-green in Classic and are flat light-on-dark in Dark.
- Mode selectors use lower-case words ("read", "waveform", "volume"). Buttons are single letters (S, M, I, rec dot).
- The preset keeps Inter / JetBrains Mono (D35), with a 20 pt mono main counter, a 64 pt big counter, and lower-case mode labels.

**Density.**
- Pro Tools packs more per track than Live: up to 10 inserts + 10 sends + I/O in the header columns. The insert and send plates in the preset are 18 pt high.
- Normal and narrow strip widths of 76 and 46 pt are ours, since none are published.

**D6/D44/D60 note.** D60 allows topology and workflow only, while D64 asks for a "design palette" per program. The preset reconciles them with **role-faithful, value-original** colours: same roles and hue families, our own values, our type and shapes, no icons or artwork. Whether Jorik wants this closer (as D61 allows for EQ and reverb) is open question Q-D1.

---

## 3. Document model ("DOM") of a Pro Tools session

What follows can be known from documentation, from AAF and text exports, and from PTSL's public command list. It is a **conceptual** model, not the `.ptx` layout, which is not public.

```
Session
├─ format: sample rate, bit depth, file type, pan depth, interleaved          [RG Session Setup]
├─ timecode: start TC, frame rate (23.976 … 120 DF), feet+frames rate, pull up/down
├─ conductor: tempo map, meter map, key signatures, chord symbols
├─ memory locations (≤ 32 000): marker | selection | general-properties
│     · marker ruler (Main, 2–5) or track (track markers, 2023.6)
│     · reference Bar|Beat or Absolute; name, comments, colour
│     · general properties: zoom, pre/post-roll, track show/hide, heights, group enables, window config
├─ window configurations (≤ 99)
├─ I/O setup: input / output / bus paths (+ sub-paths), inserts (HW), mic preamps, delay comp
├─ groups (a–z ids, edit / mix / both; attributes: what follows)                     ← model needed
├─ clip list: whole-file clips, sub-clips, clip groups; media refs (online/offline)
└─ tracks[] (ordered; may nest in folders)
     ├─ type: audio | aux | master | vca | midi | instrument | folder(basic|routing) | video
     ├─ name, comments, colour, active/inactive, hidden, timebase (samples|ticks), height, view
     ├─ channel format (mono…9.1.6, ambisonics), voice, user delay, freeze/commit state
     ├─ input path, output path(s), (folder: members)
     ├─ inserts A–J: plug-in (AAX) | HW insert; bypass; state chunk                       (AAX only)
     ├─ sends A–J: target bus, level, pan, pre/post, mute
     ├─ fader: volume (≤ +12 dB), pan (1–2 knobs), mute, solo, record, input monitor, automation mode
     ├─ VCA assignment (via mix group)
     ├─ playlists[]: main + alternates; target flag
     │     └─ clips: source clip ref, position, offset/sync point, length, mute, lock, rating, colour,
     │               clip gain (static | breakpoints), clip effects chain, loop, elastic warp markers,
     │               fades in/out, crossfades (placement, shapes, slope, link)
     ├─ automation playlists: one per parameter (volume, trim, pan, mute, sends, plug-in params)
     └─ elastic audio: algorithm, analysis/event markers, warp markers
```

### 3.1 Compared with `core.Project` (main @ e9621cf)

| Pro Tools | 3DAW | Gap |
|---|---|---|
| Session format, SR | `Project.sample_rate` | ok |
| Timecode start, frame rate | – | **add** `session_start` and `frame_rate` (post work, AAF, text) |
| Tempo / meter / key / chord maps | `tempo_bpm`, `beats_per_bar` (constant) | **tempo map + meter map** (needed for every import route) |
| Memory locations / markers / rulers | – | **markers** (id, tick or sample, name, comment, colour, ruler id, optional track), selection locations, ruler list |
| Track types | `TrackRole` normal/group/ret/main × `TrackKind` audio/midi | Map aux → `ret` or a new `aux` role (an aux in Pro Tools is any bus input, not only a send return). **VCA** role. **Basic folder** (no audio), as distinct from a routing folder (= our `group`). Master per path. |
| Inactive / hidden | – | `active`, `hidden` flags |
| Channel format | Mono-ish (M1) | multichannel formats, later |
| I/O paths, buses | Implicit (group → parent, returns → main) | **bus objects** with names. Track input = bus or hardware. Output = bus or path. |
| Inserts A–J | `devices` (unbounded) | ok (Pro Tools caps at 10; ours is a superset). Insert **slot letter** is a view mapping. |
| Sends A–J | `sends[12]`, pre/post, gain | add send **pan** and **mute**; a target can be any bus |
| Volume, pan, mute, solo | ok | ok; fader range +12 dB in preset |
| Automation modes | – | per-track `auto_mode` + write logic (D51 touch/latch) |
| Automation playlists | `AutoLane` + `AutoPoint` | ok; **trim** lanes (relative) and coalesce are new |
| Playlists | One clip list per track | **`Playlist` entity**: track.playlists[], `main`, `target`; clips belong to a playlist. Comp lanes = playlists shown as lanes. |
| Clip: position, length, offset, name, colour, mute | `Clip` (mute only on MIDI clips) | add audio clip **mute**, **lock**, **rating**, sync point, loop |
| Clip gain | `gain_db` static | **clip gain envelope** (points, bend) + bypass |
| Fades / crossfades | `fade_in/out` lengths + 1 shape | in and out **curves** (shape, slope), **crossfade objects** between adjacent clips (placement, link) |
| Clip groups | – | later; Pro Tools forbids them in Playlists view |
| Clip effects | – | could be a per-clip `Device` chain (D17/D62 already put shaper lanes on clips) |
| Elastic audio | `Warp`, `WarpMarker` per clip | ok (algorithm names differ) |
| Groups (edit/mix) | – | **groups** with attributes (selection, volume, mute, solo…, a–z) |
| Window configurations | – | view state (per user) |

---

## 4. Interchange: what carries what

### 4.1 Matrix (Pro Tools side)

| Data | AAF from PT | OMF from PT | Session Info as Text | MIDI (SMF) | BWF stems | ADM BWF |
|---|---|---|---|---|---|---|
| Media | ✅ linked / copied / consolidated with handles / embedded; BWF, AIFF, MXF | ✅ (multichannel → multi-mono) | file names + paths | – | ✅ rendered | ✅ beds + objects |
| Clip positions, lengths | ✅ (sample-accurate unless "quantize to frames") | ✅ | ✅ (positions only) | – | via `bext` TimeReference | – |
| Clip source offsets | ✅ | ✅ | ❌ | – | – | – |
| Clip names | ✅ | ✅ | ✅ | – | file names | – |
| Clip mute | unverified | unverified | ✅ | – | – | – |
| Fades / crossfades | **rendered** to files (LibAAF can recover the curve span) | rendered | spans (with "Show Crossfades") | – | baked | baked |
| Clip gain | static −∞…+12 dB as metadata **only with Enforce Avid Compatibility**; dynamic gain is rendered | ❌ | ❌ | – | baked | baked |
| Volume / pan automation | ✅ **only if** Enforce Avid Compatibility **and** Quantize-to-Frames are both off | same | ❌ | MIDI vol/pan only | baked | object pan → pan automation on import |
| Markers | ❌ (PT export) / ✅ on import (Media Composer markers) | ❌ | ✅ incl. rulers, track markers, comments | ✅ | – | – |
| Tempo / meter | ❌ (presumed) | ❌ | ❌ | ✅ | – | – |
| MIDI notes | ❌ | ❌ | ❌ (MIDI EDLs not exported) | ✅ | – | – |
| Track names | ✅ | ✅ | ✅ | ✅ | file names | object/bed names |
| Comments, inactive/hidden, user delay | ❌ | ❌ | ✅ | – | – | – |
| Plug-ins | ❌ | ❌ | **names + instance counts** | – | baked | baked |
| Sends, buses, routing, groups, VCAs | ❌ | ❌ | ❌ | – | baked | bed/object assignment |
| Alternate playlists / comps | ❌ (active playlist only) | ❌ | ❌ (active only) | – | – | – |
| Elastic Audio | ❌ | ❌ | ❌ | – | baked | baked |

Sources: RG p.607–616 for AAF/OMF export, including the verbatim exclusions "Elastic Audio, plug-in assignments, parameters, markers, routing, or grouping". RG p.595–604 for import. RG p.575–576 for MIDI. RG p.617–618 for timestamps. RG p.1597–1602 for ADM. RG p.676–679 / RG25 for Session Info as Text.

### 4.2 AAF

- **Specs.** AMWA MS-01 AAF Object Specification v1.1 (https://static.amwa.tv/ms-01-aaf-object-spec.pdf), AAF Edit Protocol (AS-01), and the Low-Level Container spec. The container is Microsoft Compound File Binary, which is openly specified.
- **Libraries.**
  - **LibAAF** (GPL-2.0-or-later, read-only C, used by Ardour 8): https://github.com/agfline/LibAAF. GPL-2+ code can be combined into our AGPL-3 work. It has Pro Tools-specific handling: real-fade recovery from rendered fade clips (`--pt-true-fades`) and removal of the frame-padding "sample accurate edit" clips (`--pt-remove-sae`). Its test folder has public Pro Tools AAFs: `PT_Fades*.aaf`, `PT_Audio_Levels-*.aaf`, multichannel stereo/5.1/7.1, embedded/WAV/AIFF/MXF, and eight languages.
  - **pyaaf2** (MIT, read+write, Python): https://github.com/markreidvfx/pyaaf2. The best reference for a Zig writer.
  - **AAF SDK** (AAF SDK Public Source License v2.0): its AGPL compatibility is unclear. Use it only as a reference.
- **Importer scope (3DAW).**
  - Tracks, clips with offsets, media (link or copy), static clip gain, volume and pan automation, track solo/mute, Avid markers (from Media Composer), and timecode start.
  - Fades are recovered heuristically, in LibAAF's style: rendered fade media next to a clip becomes a fade of that length with an equal-power curve, marked as "recovered".
- **Exporter scope (3DAW → Pro Tools).**
  - Linked BWF + consolidated media with handles. Clips with offsets.
  - Clip gain as AAF clip gain (static). Dynamic clip gain is rendered or converted to volume automation, as the user chooses.
  - Volume and pan automation. Fades as AAF transitions, *or* rendered (Pro Tools re-renders anyway). Markers in Avid form. Sequence name.
  - Test with Pro Tools' AAF import options: "Import Clip Gain", "Import Volume Automation", "Markers To Import" [RG p.603–604].
- **Build options** (open question Q-I2):
  - (a) Vendor LibAAF for import and write our own Zig AAF writer.
  - (b) Write a Zig CFB + AAF reader/writer from the specs, with pyaaf2 as the readable reference. That is cleaner and Zig-everywhere (D66), but more work.
  - (c) pyaaf2 as an external helper process. Fastest for experiments.

### 4.3 OMF 2.0

- Legacy. Pro Tools imports and exports it, but with no clip gain and no multichannel.
- The spec exists only as an archived 2.1 PDF.
- Ardour's old `omftool` (GPL) is bit-rotted. LibAAF does not read OMF.
- **Recommendation:** import only, low priority. AAF covers it.

### 4.4 Session Info as Text

- **Dialog options.** File list, clip list, markers, plug-in list, track EDLs (all or selected), sub-frames, user timestamps, fade handling (show / don't show / combine), time format (Timecode, Bars:Beats, Min:Secs, Feet+Frames, Samples), and file encoding (UTF-8 or "TextEdit", which is Mac Roman) [RG p.676–679].
- **"In extreme circumstances the EDL can be used to recreate the entire session"** (RG): Avid itself frames it as a conform source.
- **Format, as observed.**
  - The header is `KEY:\tvalue` lines.
  - Section titles are letter-spaced capitals with two spaces between words, e.g. `T R A C K  L I S T I N G`.
  - Cells are space-padded and tab-separated.
  - Fades appear as pseudo-clips `(fade in)` / `(fade out)` / `(cross fade)`.
  - Multichannel tracks list one block per channel.
  - Since 2023.12 the markers table has `TRACK NAME` and `TRACK TYPE` (Ruler/Track) columns. `TIME REFERENCE` is in samples, or `bar|beat` when UNITS = Ticks.
- **Prototype.** `experiments/R20-pro-tools/ptinfo.py` reads all of this and converts times to samples: drop-frame and sub-frames included, Bars|Beats flagged as unresolvable. Tests:
  - a synthetic fixture;
  - three public exports from `orchetect/swift-daw-file-tools` (MIT, PT 2020.3 and 2023.12), all parsed with no warnings;
  - fade-folding.
- Other parsers: ptulsconv (MIT, https://github.com/iluvcapra/ptulsconv) and swift-daw-file-tools (MIT).
- **Use.** A companion to AAF that adds markers, clip mute, comments, plug-in names (a checklist for the user), inactive/hidden state, and fade spans. On its own it rebuilds a session's **layout without offsets**, which is enough for a spotting or edit review but not for a playable import.

### 4.5 PTSL (Pro Tools Scripting SDK)

- gRPC on `localhost:31416`, since 2022.12. It is free, but needs an Avid developer account and a click-through licence. Avid "certifies" SDK apps before distribution, per Production Expert (https://www.production-expert.com/production-expert-1/avid-scripting-sdk-deeper-control-of-pro-tools-is-coming).
- It exposes, among others, `ExportSessionInfoAsText` (also as a string), `ExportSelectedTracksAsAAFOMF`, `GetTrackList`, `GetTrackPlaylists`, `GetPlaylistElements`, `GetTrackControlBreakpoints` (automation!), `GetMemoryLocations`, `Import`, `Spot`, `CreateNewTracks`, and transport and events.
- Open client: **py-ptsl** (BSD-3, https://github.com/iluvcapra/py-ptsl).
- **What it could add:** alternate playlists and their elements, *all* automation breakpoints including plug-in parameters, and memory locations with full fidelity. That is far more than AAF.
- **Constraints.** It runs against the *user's own licensed* Pro Tools. Licence terms for an AGPL client are unknown, so it should not ship inside the AGPL binary until they are read (open question Q-I3).

### 4.6 What not to touch

- **`.ptx` / `.ptf` / `.pts`** are scrambled. `ptformat` (LGPL, Zammit/Gareus) un-XORs them (`PTFFormat::unxor`, the `ptunxor` tool), and Ardour's "Import PT Session" is built on it. Breaking that scrambling falls under D2/D25 ("no breaking encryption"). We do not read, port or link either. **AATranslator** (closed, commercial) reads and writes `.ptx`; how it does so is undisclosed.
- **Identification only:** PRONOM fmt/1727 publishes a `.ptx` magic signature (https://www.nationalarchives.gov.uk/PRONOM/fmt/1727). 3DAW may sniff it, then say "this is a Pro Tools session; in Pro Tools use File > Export > Selected Tracks as AAF + Session Info as Text + MIDI".
- **`.rgrp`** (clip group files) is undocumented. Avoid it.
- **Avid Cloud Collaboration** is proprietary and has no API. Not a route.

### 4.7 Other routes

- **MIDI export** [RG p.575–576]: SMF 0/1 with notes, CCs, program changes, sysex, **tempo, meter, markers**, key signatures and an SMPTE offset. Our `io/smf.zig` exists; import of tempo, meter and markers needs the model features above.
- **BWF stems.** Write `bext` TimeReference = (session start TC + position) in samples, so that Pro Tools' "Spot to Original Time Stamp" lands each stem in place (EBU Tech 3285). The exact chunk Pro Tools uses for the *user* timestamp is unverified.
- **ADM BWF** (ITU-R BS.2076 / BS.2088, Dolby Atmos Master ADM Profile). Pro Tools imports it via Import Session Data, including **object pan → pan automation** [RG p.1597–1599]. EBU's libadm and libbw64 are Apache-2.0. This is the richest automation path *into* Pro Tools for spatial mixes, and it fits a later Atmos milestone.
- **DAWproject** (Bitwig/PreSonus, open) is not supported by Pro Tools. AATranslator converts it. It stays relevant for R18/R19.

---

## 5. Preset file (draft schema, shared with R18/R19)

`design/presets/pro-tools.zon` has four separable parts. It passes `zig ast-check`; no loader exists yet.

1. **`workspaces`.** Each workspace is a D27 area tree.
   - Fields: `split` (vertical/horizontal), `children`, sizes as `fraction` / `pt` / `fill`, `editor` (editor-type id), and a per-editor `config`.
   - Flags: `collapsible`, `hidden`, `collapsed`.
   - `toggle_group` lets one key cycle Edit ⇄ Mix. `floating = true` marks the Pro Tools floating windows.
2. **`editing`.** Edit-model defaults the preset switches on: edit mode, grid, nudge, Smart Tool zones, selection links, keyboard focus, named track heights, default fade, automation modes, playlist naming. These need the model features from §3. A preset can only *select* behaviours the core has.
3. **`keymap`.** Key → command-palette action (D32). `cmdfocus:` keys only fire with Commands focus. `gap = true` marks actions that don't exist yet (57 of 74 bindings).
4. **`palette`.** A theme in R14 §5.2 terms, `extends: builtin:3daw-default`: colour roles, meter, track colour model, waveform mode, type, controls, shapes.

Preset ≠ theme (R14 §7). Layout, editing and keymap form the preset. The palette is a theme the preset *suggests*, and the two combine freely.

---

## 6. Collaboration: a Pro Tools user and a 3DAW user

**Realistic path today (once the importer and exporter exist).**

```
Pro Tools user                                3DAW user
──────────────                                ─────────
File > Export > Selected Tracks as AAF  ───►  import AAF   (media, clips, offsets, static clip gain,
  (Link/Consolidate + handles, Enforce            vol/pan automation if exported without EAC)
   Avid Compat OFF for automation …)
File > Export > Session Info as Text    ───►  merge: markers, clip mute, comments, plug-in names
File > Export > MIDI (type 1)           ───►  merge: tempo/meter map, markers, MIDI clips
(+ printed stems of FX returns/buses)   ───►  stems on audio tracks for anything not representable
                                              … edit / comp / mix in 3DAW …
import AAF (+ Import Clip Gain,         ◄───  export AAF  (linked BWF + handles, clip gain static,
  Import Volume Automation, Markers)              volume/pan automation, markers, sequence name)
import MIDI, spot BWF stems             ◄───  export SMF type 1 + BWF stems with bext TimeReference
read "session notes" (plug-ins, sends,  ◄───  export notes.txt / .pdf: inserts, sends, routing per track
  routing) and rebuild by hand
```

**What is lost each way.**
- Plug-in instances and state. AAX vs VST3/AU/CLAP are different builds even from the same vendor; preset files might map per vendor (open question).
- Sends, buses, VCAs and groups.
- Alternate playlists and comps: the active playlist only, unless we export each playlist as an extra track (a workable convention, noted as an option).
- Elastic Audio and warp, clip effects, and the fade *shapes*: fades are rendered by Pro Tools and recovered approximately.
- Dynamic clip gain from Pro Tools: rendered, unless the user exports with clip gain converted to volume automation first.

**Live co-editing (D14).** Real-time collaboration with a Pro Tools user is not possible without Avid's cloud. The practical model is **round-trip handoff**, with a project-diff view in 3DAW showing what changed since the last AAF.

**What "Pro Tools-level for editing" needs in 3DAW.** Ordered by dependency.

1. **Time selection + range commands.** A selection object (tracks × time range); separate (split at the selection edges), heal, trim to selection, delete/cut/copy/paste of ranges, insert silence, consolidate. *Foundation for everything below.*
2. **Edit modes.** Slip (current behaviour), Grid absolute/relative, Shuffle (ripple on the track, then optional across tracks), Spot (type a time, or "original timestamp"), and a snap overlay. Nudge by a time value: clip, contents, boundaries, selection edges.
3. **Playlists + comping.** `Playlist` entity, main/target, lanes view, solo lane, copy/move the selection to the target, ratings and rating filter, loop-record → playlists, and edit groups that keep the targets aligned. CRDT note (R6): playlists are just lists of clips keyed by id, so they need no special merge rules.
4. **Clip gain envelope.** Breakpoints with bend (reuse `AutoPoint` maths), applied before the inserts. Plus the badge, nudge ±1 dB, render, and convert to and from volume automation.
5. **Fades and crossfades.** In/out curves (Standard, S, seven presets → our shape library), Equal Power/Gain, crossfade objects (pre/centre/post, linked/unlinked), batch fades, auto-fades (short de-click fades on every edit).
6. **Markers / memory locations / tempo map.** Five rulers plus track markers. Location types marker / selection / general-properties. Keypad recall. A tempo and meter map (also needed by R18/R19).
7. **Smart Tool.** One tool with zones (selector, grabber, trim, fades, crossfade), the F5–F10 tools, and Tab to transients (we have onset detection from M4 stretch).
8. **Automation modes.** Off/Read/Touch/Latch/Touch-Latch/Write/Trim, write-on-stop, Preview/Capture (later), coalesce trim.
9. **Mixer topology.** Named buses and paths, auxes, VCA masters, basic vs routing folders, inactive/hidden tracks, edit/mix groups a–z.
10. **Track compositing helpers.** "Match alternate clips" and cycling material through playlists (Cmd+Shift+Up/Down), which needs 3 and 1.

---

## 7. Gap list, by size

| # | Gap | Area | Size | Needed by |
|---|---|---|---|---|
| G1 | Time selection + separate/heal/trim/consolidate | core + arrangement | L | everything editing; R18 (Live has it), R19 |
| G2 | Tempo / meter map, markers (rulers, track markers) | core + ruler | L | all importers (AAF TC, MIDI, ALS, FLP) |
| G3 | Playlists + comp lanes + ratings + target | core + arrangement | L | Pro Tools preset; Live 12 take lanes (R18) |
| G4 | Edit modes + nudge + grid modes | arrangement | M | Pro Tools preset |
| G5 | Clip gain envelope | core + engine + clip UI | M | AAF import/export |
| G6 | Crossfades, fade curves | core + engine (`dsp/fade.zig` exists) | M | AAF, editing |
| G7 | Automation modes (write from controls) | engine + UI | M | D51, Pro Tools workflow |
| G8 | Buses/paths, aux role, VCA, folders, inactive/hidden, groups | core + mixer | L | Mix workspace, AAF track mapping |
| G9 | D27 workspace tabs, toggle group, floating areas, window configurations | UI shell | M | every preset (R18/R19/R20) |
| G10 | Arrangement header columns (I/O, inserts, sends, comments) | arrangement | M | Edit workspace |
| G11 | Toolbar editor, multi-ruler stack, Universe, lists (tracks, groups, clips, memory locations) | UI editors | M each | Edit workspace |
| G12 | Key map per preset + keyboard focus modes | input | S–M | Pro Tools keys |
| G13 | AAF reader/writer (Zig or vendored LibAAF) | io | L | interchange |
| G14 | Session Info as Text reader (port `ptinfo.py` to Zig) | io | S | interchange |
| G15 | Session timecode start + frame rate | core | S | AAF, text, post work |

---

## 8. Experiment record

- `experiments/R20-pro-tools/ptinfo.py` and `test_ptinfo.py`: all pass (`python3 -I test_ptinfo.py`).
- With `PTINFO_SAMPLES` pointing at three public exports (swift-daw-file-tools, MIT), all three parse with no warnings. Positions were checked by hand: at 23.976 fps with a 00:59:55:00 start, a fade-in at 01:00:01:04 lands at 296 296 samples.
- `design/presets/pro-tools.zon` passes `zig ast-check` (Zig 0.16.0).
- Not done: an AAF probe against LibAAF's public Pro Tools AAFs (needs a download, so it is left for an approved round), and a `.ptx` magic sniff.

---

## 9. Open questions (for Jorik / the grill)

**Layout and design**
- **Q-L1 Preset name in the UI.** Neutral "Edit + Mix" (R14 §7.4) or "Pro Tools-style"? D60 forbids trademarks in the UI.
- **Q-L2 Floating windows.** Pro Tools floats the MIDI editor, memory locations, big counter and others. Do we allow floating areas (D26 keeps glass for overlays only), or always dock them as areas?
- **Q-L3 Window configurations.** Per user only, or optionally stored in the project (shared with collaborators, D14)?
- **Q-L4 Key conflicts.** Pro Tools' Cmd+Space (record) clashes with D27's maximise; F-keys clash with macOS media keys; numeric-keypad workflows assume a full keyboard. Do we accept per-preset rebinding of core keys?
- **Q-D1 Palette closeness.** Role-faithful, value-original (the current proposal), or a closer visual match as D61 allows for EQ and reverb?
- **Q-D2 Clip colouring.** In this preset, clip colour = track colour (Pro Tools default) instead of rainbow (D28)?

**Editing model**
- **Q-E1 Playlists vs take lanes.** One model for Pro Tools playlists, Live 12 take lanes (R18) and FL (R19)? Proposal: `Playlist` per track with `main`/`target`, and Live take lanes = playlists shown as lanes.
- **Q-E2 Clip gain + `gain_db`.** Make the static `gain_db` the envelope's offset, or replace it?
- **Q-E3 Shuffle across tracks.** Pro Tools ripples per track (grouped tracks follow). Do we also want Live/Logic-style global ripple?
- **Q-E4 Score editor.** In scope at all?

**Interchange**
- **Q-I1 Priority.** AAF import first (Pro Tools → 3DAW is the common need), or export first (to send work to a Pro Tools studio)?
- **Q-I2 AAF implementation.** Vendor LibAAF (GPL-2+, C, read-only), or write a Zig CFB+AAF reader/writer from the AMWA specs with pyaaf2 (MIT) as reference? D66 leans Zig.
- **Q-I3 PTSL.** Ship a bridge? Someone needs to read Avid's SDK agreement (behind an Avid account). Until then it stays a user-run external script, not part of 3DAW.
- **Q-I4 Alternate playlists in AAF.** Export each alternate playlist as an extra muted track (a convention Pro Tools users can recomp from)?
- **Q-I5 Plug-in mapping.** Keep a table of AAX ↔ VST3/AU/CLAP equivalents (same vendor) so a "session notes" sidecar can suggest replacements?
- **Q-I6 Downloads for tests.** May the next round download LibAAF's Pro Tools test AAFs and the 21 swift-daw-file-tools text exports into an untracked test folder?

---

## 10. Sources

- Avid, *Pro Tools Reference Guide 2024.10*: https://resources.avid.com/SupportFiles/PT/Pro_Tools_Reference_Guide_2024.10.pdf
- Avid, *Pro Tools Reference Guide 2025.10*: https://resources.avid.com/SupportFiles/PT/Pro_Tools_Reference_Guide_2025.10.pdf
- Avid, *Pro Tools Shortcuts 2024.10*: https://resources.avid.com/SupportFiles/PT/Pro_Tools_Shortcuts_2024.10.pdf
- Avid, *What's New in Pro Tools 2021.6*: https://resources.avid.com/SupportFiles/PT/Whats_New_in_Pro_Tools_2021.6.pdf
- Avid, What's New 2023.6 / 2023.12 / 2024.6 / 2024.10 / 2025.6 / 2025.10 / 2025.12: https://www.avid.com/resource-center/whats-new-in-pro-tools-202312 (and siblings)
- Avid, PTSL announcement: https://www.avid.com/press-room/2023/02/avid-delivers-new-era-of-openness-with-scripting-software-development-kit-for-pro-tools
- Production Expert:
  - 2020.11 release: https://www.production-expert.com/home-page/pro-tools-2020-11-released
  - Automation: https://www.production-expert.com/production-expert-1/everything-you-need-to-know-about-pro-tools-automation
  - Release history: https://www.production-expert.com/production-expert-1/every-pro-tools-release-in-the-last-five-years-a-working-professionals-reference
  - Scripting SDK: https://www.production-expert.com/production-expert-1/avid-scripting-sdk-deeper-control-of-pro-tools-is-coming
- Sound on Sound:
  - Playlists: https://www.soundonsound.com/techniques/pro-tools-how-work-playlists
  - Folder tracks: https://www.soundonsound.com/techniques/pro-tools-folder-tracks-20203
  - 2021.6: https://www.soundonsound.com/techniques/pro-tools-exploring-20216
- Bedroom Producers Blog, Dark theme: https://bedroomproducersblog.com/2020/11/13/pro-tools-carbon/
- AMWA AAF Object Specification v1.1: https://static.amwa.tv/ms-01-aaf-object-spec.pdf
- AAF downloads: https://aafassociation.org/downloads.html
- LibAAF: https://github.com/agfline/LibAAF
- pyaaf2: https://github.com/markreidvfx/pyaaf2
- Ardour manual, interchange: https://manual.ardour.org/working-with-sessions/interchange-with-other-daws/
- py-ptsl: https://github.com/iluvcapra/py-ptsl
- ptulsconv: https://github.com/iluvcapra/ptulsconv
- swift-daw-file-tools: https://github.com/orchetect/swift-daw-file-tools
- PRONOM fmt/1727 (.ptx signature): https://www.nationalarchives.gov.uk/PRONOM/fmt/1727
- ptformat, cited only to name what we avoid: https://github.com/zamaudio/ptformat
- EBU Tech 3285 (BWF): https://tech.ebu.ch/docs/tech/tech3285.pdf
- ITU-R BS.2088-2: https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.2088-2-202511-I!!PDF-E.pdf
- Dolby Atmos Master ADM Profile: https://developer.dolby.com/globalassets/documentation/technology/dolby_atmos_master_adm_profile_v1.0.pdf
- EBU ADM libraries: https://github.com/ebu
- AATranslator: https://www.aatranslator.com.au/
