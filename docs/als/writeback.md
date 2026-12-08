# `.als` write-back (D71, first in the exchange order)

Status: **written, round-trip tested, not yet opened in Live.** The single Live open test is
D74's job (integrator + Jorik); its checklist is at the end.

Code: `src/io/als_write.zig` (writer), `src/io/als_tmpl/*.xml` (templates),
`scripts/als_templates.py` (builds the templates). Entry points: MCP `project_export_als {path}`,
command palette (⌘K) **Export Ableton set (.als)** (`export /path/Set.als`), `App.exportAls`.

## How it works

Clean-room (D2, D25): every element we write is a **template cut from a set Live 12.2.7 saved**
(Jorik's own sets, read-only), emptied of content and filled with our values. Nothing of Live's
program is inspected.

- `scripts/als_templates.py SETS.txt` takes the skeleton (LiveSet, Main/PreHear tracks, 8
  scenes, transport, view state), the audio track, return track, take lane and send slot from
  the repo fixture (`experiments/R10-formats/fixtures/taigidechted.als`), and the smallest
  Live-12.2.7 instance of every other element from the listed sets: MIDI track, group track,
  MIDI clip, EQ Eight, Compressor, Limiter, Saturator, Delay, Reverb, Multiband Dynamics,
  Utility, VST3 `PluginDevice`, `AuPluginDevice`.
- Stripping: clips, devices, envelopes, plug-in parameter lists, browser/preset references
  (`SourceContext`, `LastPresetRef`, `PresetRef`), user names and window positions are removed.
  The script refuses to write a template that still holds a personal path or routes to another
  track.
- Placeholders: `{{KEY}}` values, `{{P.Path.To.Param=default}}` device parameters (the default
  is the source set's value), `{{*KEY}}` child blocks, `{{@N}}` pointee-space ids.
- Ids: `AutomationTarget`, every `…Target`, `Pointee` and `ControllerTargets.N` share one id
  space with `NextPointeeId`. Each inserted template gets a fresh range (its ids shifted past
  everything written so far); `NextPointeeId` is written above the highest. Sibling-local ids
  (track, clip, KeyTrack, TakeLane, WarpMarker, send slot) are numbered per list.
- Clip slots: every track template carries 8 empty slots, matching the skeleton's 8 scenes.

This is generate mode. R18's patch mode (keep an imported set's tree and patch it) needs origin
keys in the core model; the templates here are what patch mode also needs for new entities.

## What is written

| 3DAW | Live set |
|---|---|
| tempo, beats per bar | `Tempo`, `TimeSignature` (n/4; enum = n−1 + 99·log2 4) |
| audio / MIDI / group / return tracks, main | `AudioTrack`, `MidiTrack`, `GroupTrack`, `ReturnTrack` (after all others), `MainTrack` |
| track order | groups followed by their children (Live's flat list + `TrackGroupId`) |
| name, colour | `Name`, `Color` (index of the nearest `clip_palette` entry; exact for colours that came from Live) |
| volume, pan, mute, solo | `Volume` (linear, clamped to Live's −70…+6 dB), `Pan`, `Speaker`, `SoloSink` |
| group membership | `TrackGroupId` + output `AudioOut/GroupTrack` |
| sends | one `TrackSendHolder` per return; pre/post per return in `SendsPre` (pre when every send to it is pre) |
| audio clip | `Time`, `CurrentStart/End`, `Loop` (start/end markers), `SampleRef` (absolute path, path relative to the set, size, mod date, rate, length), `SampleVolume`, `IsWarped`, `WarpMode`, `WarpMarkers`, `PitchCoarse/Fine` |
| unwarped audio | content in seconds: start = offset ÷ rate, end = start + length at the set tempo |
| warped audio | content in beats through the markers (`SecTime` = frame ÷ rate, `BeatTime` = tick ÷ 705 600) |
| MIDI clip | notes grouped by key (`KeyTrack`), `Velocity` 1–127, muted note = `IsEnabled="false"`, muted clip = `Disabled` |
| playlists (D69) | `TakeLanes` (one per playlist, its clips inside), folded unless lanes are shown |
| VST3 | `PluginDevice/Vst3PluginInfo`: class id as 4 signed `Uid/Fields.N`, `DeviceType` 1 instrument / 2 effect, our JUCE state split back into `ProcessorState` / `ControllerState` (hex, 80 chars per line) |
| AU | `AuPluginDevice/AuPluginInfo`: type/subtype/manufacturer as integers, the ClassInfo plist as `Buffer` |
| EQ | EQ Eight, bands 1–8 (mode, freq, gain ±15 dB, Q), output gain → Global Gain |
| compressor | Compressor: threshold (linear), ratio, knee, attack, release, peak/RMS, makeup, dry/wet, look-ahead |
| limiter | Limiter: gain, ceiling, release, look-ahead |
| saturator | Saturator: drive, curve (Soft → Soft Sine, Hard → Digital Clip, Tube → Analog Clip, Fold → Sinoid Fold), output, dry/wet |
| delay | Delay: sync, time / synced 16ths (nearest of 1,2,3,4,5,6,8,16), feedback, ping-pong, HP/LP → band filter (centre + width), dry/wet |
| reverb | Reverb: decay, pre-delay, width, mix (→ `MixDirect`, see open questions) |
| multiband | Multiband Dynamics with the template's settings (no mapping yet) |
| shaper, Tune, CLAP plug-ins | a neutral Utility named `3DAW Shaper (not exported)` etc. so the chain position survives |
| MIDI track without an instrument | a neutral Utility (`3DAW: no instrument`) first in the chain, so Live (and our import) do not take the first effect plug-in for the instrument |

Before writing, the app saves running plug-ins' current state into the project folder, as a
save does, so the set gets what you hear.

## What is lossy (reported in `not_exported` / the log)

- Automation lanes, modulators and routes, shaper lanes, hosted shaper modules.
- Clip fades (`Fades` written as 0: their unit in Live is unverified) and clip gain envelopes.
- Linked clips become independent clips (Live has no links); loops that were unrolled on import
  stay unrolled.
- Clips on group, return or main tracks (Live's have none); audio clips on MIDI tracks and the
  reverse.
- EQ: bands 9–24, band-pass / tilt shapes (written as bells), L/R/M/S placement, dynamic bands,
  band bypass; gains beyond ±15 dB and Q beyond 0.1–18 are clamped.
- Native devices other than EQ: parameters without a Live equivalent keep the template's value;
  on re-import Live's devices other than EQ Eight and Utility are skipped (as for any set), so
  they do not round-trip into 3DAW.
- VST2 plug-ins that were imported as their VST3/AU are written back as that VST3/AU (the VST2
  origin is not kept in the model).
- AU state is written as our host saved it. JUCE's AU host saves the ClassInfo plist, which may
  be binary where Live writes XML (see the checklist).
- `OriginalCrc` is 0 (Live's checksum is not known); `OriginalFileSize` and `LastModDate` are real.
- Track volume above +6 dB is clamped; sends to/from return tracks are not written (as on import).
- Media is referenced where it is; nothing is collected into the set's folder.

Also changed on import (needed for the round trip): a deactivated MIDI clip now imports as a
**muted** clip instead of being dropped (`muted_midi_clips`); deactivated audio clips are still
skipped (core audio clips have no mute).

## Tests

- `zig build test-io`:
  - templates: every placeholder filled, XML well formed, pointee ids unique and below
    `NextPointeeId`, names escaped;
  - synthetic project → `.als` → project: groups, returns, sends, EQ, AU and VST3 with state
    bytes, warped clip with 3 markers + mode + pitch, unwarped clip with gain, MIDI notes with a
    muted note, a muted clip, a take lane, main gain, 3/4 meter;
  - R10 fixture: `.als` → project → `.als` → project equal;
  - opt-in sweep: `TDAW_ALS_SWEEP=list.txt zig build test-io` runs the same round trip on every
    set in the list (one absolute path per line).
- Sweep result (2026-12-08): **353 of 353** of Jorik's local Live 12.0–12.2 sets round-trip
  (1 607 plug-ins, every state byte-identical after the trip).
- "Equal" compares: tempo, meter, track order, names, roles, kinds, colours, gain (±0.01 dB),
  pan, mute, solo, parents, sends, playlists, EQ bands 1–8, plug-in format / uid / name /
  instrument / bypass / **state bytes**, audio clips (position, length, offset ±1 frame, gain,
  warp, markers, media rate + length, lane), MIDI clips (position, length, offset, mute, lane)
  and the notes each plays. Not compared: ids, links, media file names.

## Checklist for the one Live open test (D74)

Run with Jorik, on his Live 12 (12.2.7 or later), computer use approved by him at the time.

1. Export a test project that has: an audio track with an unwarped clip and a warped clip
   (3+ markers, transpose), a MIDI track with a VST3 instrument and notes (one muted), a group
   with a child track, a return with a send, EQ + compressor + delay + reverb stand-ins, an AU
   effect, a take lane, a muted MIDI clip, tempo ≠ 120, 3/4. Also export one real set after
   import (e.g. `taigidechted.als` → 3DAW → `.als`).
2. Open each set in Live (File → Open). Record: does it open at all; any dialog (missing
   files, "created with a newer/older version", errors).
3. If it refuses: note the message, then try (one change at a time, re-export): `Creator` =
   the Live version string instead of "3DAW"; remove the take lanes; remove plug-in devices.
   Live's own error text says which element it trips on.
4. Check against 3DAW: track order, names, colours, group folding, volume/pan/mute/solo, send
   level and pre/post, tempo and meter, clip positions/lengths, unwarped clip start offset,
   warped clip markers and pitch, MIDI notes (muted note, muted clip), take lane and its clip.
5. Plug-ins: the VST3 instrument and AU effect load with their settings (compare a parameter
   or the sound); a binary-plist AU state is accepted (else: convert to XML plist on export).
6. Stand-ins: EQ Eight bands; Compressor threshold/ratio/attack/release; Delay time/feedback;
   Reverb decay and whether `MixDirect` is the Dry/Wet knob; Utility placeholders are neutral.
7. Missing sample check: Live finds the media by absolute path; move the set folder and check
   it finds them by the relative path.
8. Save in Live, re-import into 3DAW, compare (same equality as the tests).
9. Note anything Live "repaired" on save (diff the saved XML against ours) and feed it back
   into the templates or the writer.

## Regenerating the templates

```sh
mdfind -name .als | grep '\.als$' | grep -v /Backup/ > /tmp/sets.txt   # any list of Live sets
python3 -I scripts/als_templates.py /tmp/sets.txt
```

The script prints which set each template came from. Re-run it when a newer Live version
should be the template source; the writer only depends on the placeholder names.
