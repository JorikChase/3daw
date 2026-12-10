# R25: Live 12 preferences, compared with 3DAW

Goal (D100): Jorik tests his real Ableton workflow by hand in 3DAW. This note lists every Live 12 preference
tab and setting, says whether 3DAW has it, what it would take, and how urgent it is for that testing.

**Source and method.** This is clean-room work, based only on public knowledge of the Live 12 reference
manual's "Live Settings" chapter and the visible settings window. Nothing was decompiled or inspected. Labels
can differ slightly between 12.x releases. Where a label is uncertain, the table describes the setting.

**Priority.** P0 blocks hand-testing now, and it is done on this branch. P1 is needed for Jorik's everyday
sessions and is next. P2 is useful later. P3 is not needed, or does not apply to 3DAW. Only P0 items were
implemented; everything else is up for discussion (see the questions at the end).

**Where 3DAW shows settings.** The top bar's gear opens Settings, a menu with three submenus: Audio,
Record and MIDI inputs (plus the existing Right-click menus and Metronome). The grid button beside the gear
opens Layouts. Settings are saved in `~/Library/Application Support/3DAW/settings.zon`. The Audio panel
(Settings ▸ Audio ▸ Audio panel) shows the input meters, latencies and microphone status.

## Why recording was empty (fixed on this branch)

Jorik's log showed only `audio: MacBook Pro Speakers at 48000 Hz, buffer 128`. Three problems stacked up:

1. **The input never opened.** The engine opened the input only once a track was armed. To do that, it
   restarted the device as a private aggregate (microphone + speakers), and that aggregate used a fixed UID,
   `dev.3daw.engine.aggregate`. A private aggregate's UID is still unique across the whole system. So while
   any other 3DAW was running (and several usually are on this machine), creation failed with `'nope'`. The
   restart then failed and left no device at all. The error went to stderr, not to the log.
   *Fix:* the UID is now per process. The input is opened at start whenever an input device is selected,
   as Live does, so there is no restart when you arm. If the input fails, the output keeps running and the
   reason is logged and shown.
2. **macOS returns silence, not an error, when microphone access is blocked.** A bare `zig-out/bin/3daw`
   gets its microphone permission through the app that started it (a terminal, or the Claude app). If that
   app has no permission, every input sample is 0.0. This branch's own test run hit exactly that: the take
   was a file of zeros.
   *Fix:* 3DAW now reads the permission (AVCaptureDevice authorization status) and logs it at start. If it
   is blocked, or the input is digital silence for about 3 s, the Audio panel shows one line saying what to
   do. That line also replaces the status bar while recording on an armed audio track. MCP `status_get` has
   an `audio` object with the same information.
3. **Takes were not latency-compensated.** Takes now move earlier by input latency + output latency +
   driver error compensation, as in Live. The test run on this machine measured 33.7 + 20.0 ms.

**What Jorik needs to do for microphone access:**
- Terminal launch: open System Settings ▸ Privacy & Security ▸ Microphone and switch on the terminal app
  he starts 3DAW from (Terminal, iTerm, Ghostty…). Then quit and restart 3DAW.
- If that app is not in the list, start 3DAW once from Terminal.app. macOS then asks "Terminal would like
  to access the microphone". Answer Allow.
- Alternatively, run the packaged app (`scripts/package.sh`, then `dist/3DAW.app`). Its Info.plist already
  has `NSMicrophoneUsageDescription`, so it gets its own entry and prompt.
- Starting from inside the Claude app does not work for the microphone: Claude itself has no microphone
  permission.

**While recording:**
- Each take grows on the timeline with its waveform every frame. The audio thread sends one peak/RMS block
  per 256 input frames through a wait-free ring.
- Recording at buffer 128 measured 0 xruns, 0 dropped frames, and no change in UI frame timing.
- A loopback test shows recorded clicks land on the metronome to the sample.
- Numbers: docs/ux/audio-settings/README.md.

A fake input (`TDAW_FAKE_INPUT=1`) replaces device input with a 220 Hz test signal on inputs 1–2. Use it
to test meters and recording without a microphone. The engine tests inject input through `processCycle`.

## Display & Input

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Language | UI language | No (English only) | String tables | P3 |
| Zoom (display zoom) | Scales the whole UI 50–200 % | Partly: density (Compact/Normal/Roomy) and Retina scale | A global UI-scale factor applied to tokens | P1 |
| Follow behaviour | The playhead scrolls the view or turns pages | Yes: Follow exists (scroll) | Add a Page/Scroll choice | P2 |
| Hide labels / show info text | Fewer labels, info view | Dwell tooltips (D96), info area | — | P3 |
| Permanent scrub areas | Click in the time ruler to jump while playing | Partly: ruler locate | Scrub strip on clips | P2 |
| Pen tablet mode | Pen-friendly drag | No | Absolute-drag mode for knobs | P3 |
| Mouse wheel / trackpad zoom | Wheel/pinch zooms | Yes: pinch zoom, ⌘+wheel | — | — |
| Tooltips | Value tooltips | Yes: D96 dwell tooltips | — | — |

## Theme & Colors

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Theme | Choose a look (Light … Dark) | Yes: Layouts ▸ Looks lists every look; the top bar's Console toggle | — | — |
| Brightness / tint / contrast | Adjust the theme | Partly: MCP `ui_theme_patch` | Sliders writing a theme patch layer | P2 |
| Grid line intensity | How strong the grid lines are | No | One token + slider | P2 |
| Auto-assign track colours | New tracks get the next colour | Yes: new tracks cycle colours | Make it optional | P3 |
| Default track colour | Colour of new tracks when auto is off | No | Token | P3 |
| Clip colour follows track | New clips take the track's colour | Partly | Setting | P2 |

## Audio

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Driver type | CoreAudio (macOS) / ASIO, MME (Windows) | **Now**: CoreAudio; PipeWire/ALSA on Linux and WASAPI on Windows are picked automatically | A choice on Linux | P0 (done) |
| Audio input device | Device recorded from | **Now**: Settings ▸ Audio ▸ Input device (No input / System default / each device with inputs) | — | P0 (done) |
| Audio output device | Device played to | **Now**: separate menu; a private aggregate when the two differ | — | P0 (done) |
| Input config | Enable inputs as mono and/or stereo pairs | **Now (mono)**: enable/disable each input channel; disabled channels read silent | Stereo input pairs on tracks (track input is one mono channel today) | P1 |
| Output config | Enable outputs / pairs | **Now**: main output pair (Out 1/2, 3/4, …) | Per-track/return outputs to other pairs | P1 |
| In / out sample rate | Device rate | **Now**: chosen in the menu, saved; applies at the next start (the engine is built for one rate) | Rebuild the engine live | P1 |
| Default SR conversion quality | Quality when playing files at another rate | Fixed high-quality SRC | Setting | P3 |
| Buffer size | Device buffer (latency vs CPU) | **Now**: 32…2048, the device restarts cleanly | — | P0 (done) |
| Input / output latency (shown) | Latency the driver reports | **Now**: Audio panel, MCP | — | P0 (done) |
| Driver error compensation | Fixes misreported latency (ms) | **Now**: −5…+10 ms steps, added to the take shift | Free numeric entry | P0 (done) |
| Overall latency | In + out + compensation | **Now**: Audio panel; recorded takes move by it | — | P0 (done) |
| Reduced latency when monitoring | Monitored tracks skip plug-in delay compensation | No (no input monitoring yet) | Input monitoring first | P1 |
| Test tone, tone volume, tone frequency | Sine on the output to check routing | **Now**: on/off, −36…−6 dB, 110/440/1000 Hz, also a button in the Audio panel | — | P0 (done) |
| CPU usage simulator | Burns a share of every buffer to test headroom | **Now**: off/20/40/60/80 % | — | P2 (done, cheap) |
| Hardware setup | Opens the OS audio setup | No | Open Audio MIDI Setup | P3 |
| (input level) | Live shows input on track meters | **Now**: per-channel input meters in the Audio panel | Input meters on armed tracks | P1 |

## Link, Tempo & MIDI

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Link: show toggle, start/stop sync | Tempo/phase sync with other apps on the network | No | Link protocol (open source SDK: check licence) | P2 |
| Tempo follower | Tempo follows an audio input | No | Beat tracker on an input | P3 |
| Control surfaces (×6: script, input, output) | Remote scripts for controllers | No (MCP is the remote today) | Controller scripting or generic mapping | P1 |
| Takeover mode | None / pick-up / value scaling for MIDI-mapped knobs | No MIDI mapping yet | MIDI learn first | P1 |
| MIDI ports: Track | Port feeds armed MIDI tracks | **Now**: Settings ▸ MIDI inputs, on/off per port (all on by default, saved by name) | Per-track input port choice exists (`track_set_midi_input`) | P0 (done) |
| MIDI ports: Sync | Send/receive MIDI clock | No | Clock in/out | P2 |
| MIDI ports: Remote | Port drives MIDI mapping | No | MIDI learn | P1 |
| MIDI ports: MPE | Port sends MPE | Partly: MPE tracks exist (`track_set_mpe`) | Per-port flag | P2 |
| MIDI output ports | Send to hardware synths | No | MIDI out tracks | P2 |
| Sync delay / clock type | Clock offsets | No | With clock | P3 |

## File & Folder

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Save current Set as default | Template for new Sets | No (workspace presets cover layout only) | Default project template | P1 |
| Create analysis files | Cache waveform/warp analysis next to samples | Summaries are cached in memory | On-disk cache | P2 |
| Sample editor | External audio editor | No | Path + "Edit in…" | P3 |
| Temporary folder | Where recordings of unsaved Sets go | Recordings go to the project's `media/` | — | P3 |
| Decoding cache (folder, minimum free space, maximum size, clean up) | Decoded compressed files | Decoded in memory | Disk cache | P2 |

## Library

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| User Library location | Presets, samples, clips | Partly: ⌘K samples folder (`~/Music/3DAW Samples`), panels folder | One "User Library" root | P2 |
| Packs installation folder / downloadable packs | Pack manager | No | — | P3 |
| Browser indexing / collections | Index and colour labels | ⌘K search over sources | Collections | P2 |

## Plug-Ins

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Use AU v2 / v3 | Load Audio Units | Yes (scanned, sandboxed) | On/off switches | P2 |
| Use VST3 system / custom folder | Load VST3 | Yes (system folders) | Custom folder setting | P1 |
| Use VST2 system / custom folder | Load VST2 | No (VST3/AU/CLAP only) | — | P3 |
| Rescan | Rescan plug-ins | Yes (`--plugin-scan`, scan at start) | A menu item | P1 |
| Auto-open / multiple / auto-hide plug-in windows | Window behaviour | Docked editors + own windows | Settings | P2 |
| Plug-in buffer size | Larger buffer for plug-ins | No (one buffer) | — | P3 |

## Record, Warp & Launch

| Setting | What it does | 3DAW | What it needs | P |
|---|---|---|---|---|
| Record file type | WAV / AIFF | WAV only | — | P3 |
| Record bit depth | 16 / 24 / 32 | 24-bit fixed | 32-bit float option | P2 |
| Count-in | None / 1 / 2 / 4 bars before recording | **Now**: Settings ▸ Record ▸ Count-in. Plays from N bars earlier (negative time at bar 1); recording starts at the playhead to within one audio buffer | Metronome during the count-in when it is off | P0 (done) |
| Exclusive arm | Arming one track disarms the others (⌘ adds) | **Now**: setting, on by default. Applies in the Live-style layout, where clicks follow Live | Apply in every layout? (question 11) | P0 (done) |
| Exclusive solo | Same for solo | **Now**: as above | Same | P0 (done) |
| Record session automation in | Armed tracks / all tracks | Automation record (AUTO) for all | Setting | P2 |
| Start playback with record | Record also starts the transport | Always on (Live's default) | Setting | P3 |
| Start recording on scene launch | Scene launch records armed slots | No | Session record mode | P2 |
| Record quantisation (Live: Edit menu) | Snap recorded MIDI notes | **Now**: Settings ▸ Record ▸ Record quantisation (None, 1/4 … 1/32, triplets); note starts snap in song time, lengths kept | 1/8+1/8T combined grids | P0 (done) |
| Loop/warp short samples | Short samples import looped and warped | No | Rule on import | P1 |
| Auto-warp long samples | Long samples are tempo-analysed and warped | No (warp is manual) | Tempo detection on import | P1 |
| Default warp mode | Mode new clips warp with | **Now**: Settings ▸ Record ▸ Default warp mode (Beats by default, as in Live); new imported clips take it, so switching warp on uses it | Also for recorded takes | P0 (done) |
| Create fades on clip edges | Short default fades | Fades exist, not by default | Default fade length setting | P1 |
| Default launch mode | Trigger / gate / toggle / repeat | Clip launch modes exist (`clip_set_launch`) | Default for new clips | P1 |
| Default launch quantisation | Global launch quantisation | Yes (`session_set_quant`) | Show in settings | P2 |
| Select on launch / select next scene on launch | Selection follows launching | No | Settings | P2 |
| Clip update rate | How often clip changes apply while playing | Immediate | — | P3 |

## Licenses & Maintenance

| Setting | What it does | 3DAW | P |
|---|---|---|---|
| Authorization / licences | Copy protection | Not applicable (open source) | P3 |
| Get updates / automatic updates | Updates | Not yet | P3 |
| Send usage data | Analytics | None collected | P3 |
| In-app messages | News | None | P3 |

## Layouts (task 3)

Every workspace and layout is reachable from the top bar: the workspace tabs as before, plus the new
**Layouts** menu (grid button beside the gear):

- **Workspaces:** every open tab, to switch.
- **Presets:** every shipped and user workspace preset, to open as a tab.
- **Looks:** all 17 looks in `design/themes`.
- **Window:** split right/below, maximize/restore, float, own window, density, save workspace as a user
  preset.
- **Right-click menus:** list/radial.

The top-bar dropdowns now open far enough left that three levels of submenus cascade to the right without
covering their parents.

## Phased plan

1. **Phase 0, done on this branch.** Recording fix (input always open, per-process aggregate, latency
   compensation, permission and silence detection). Settings ▸ Audio: devices, rate, buffer, latencies,
   driver error compensation, channels, test tone, CPU usage simulator, the Audio panel with input meters.
   Settings ▸ Record: count-in, record quantisation, default warp mode, exclusive arm/solo. Settings ▸ MIDI
   inputs. The Layouts menu. settings.zon. MCP `status_get.audio`. `TDAW_FAKE_INPUT`.
2. **Phase 1, everyday sessions.** Input monitoring (In/Auto/Off per track) with input meters on armed
   tracks and reduced-latency monitoring. Stereo input pairs on tracks. Live sample-rate change without a
   restart. Auto-warp long samples and loop/warp short samples. Default clip fades and launch mode. A default
   project template. VST3 custom folder and rescan from the menu. A global UI zoom. MIDI learn with a
   takeover mode, then controller support.
3. **Phase 2.** Link, MIDI clock in/out, MIDI output tracks, 32-bit float recording, disk caches, the theme
   brightness/grid sliders, the remaining launch and selection settings, the plug-in window behaviour.
4. **Phase 3.** Language, pen mode, packs, updates.

A real settings window with tabs, like Live's, may replace the menus once Phase 1 adds more items (question
12).

## Questions for Jorik

1. Which app do you start 3DAW from (Terminal, iTerm, Ghostty, the Claude app)? Microphone access is
   granted to that app. Should the packaged 3DAW.app become the normal way to test, since it gets its own
   permission prompt?
2. Which audio interface do you use? Do you record stereo pairs (for example In 1/2 as one stereo track)?
   That decides how soon stereo input pairs come.
3. Do you monitor through Live (track monitor In/Auto) or through the interface's direct monitoring?
4. Is "sample rate applies after a restart" acceptable for now, or do you switch rates within a session?
5. Should the count-in click even when the metronome is off, as Live does?
6. Which default warp mode do you use: Beats (Live's default) or Complex / Complex Pro?
7. Record quantisation snaps note starts and keeps lengths. Is that what you expect, or should the ends
   snap too?
8. Which MIDI controllers or control surfaces do you use, and with which takeover mode?
9. Do you sync with other apps or devices (Link, MIDI clock)?
10. Is 24-bit WAV fine for recordings, or do you need 32-bit float?
11. Exclusive arm/solo follow Live only in the Live-style layout today. Should they apply in every layout?
12. Should Settings become a tabbed settings window like Live's, rather than menus?
