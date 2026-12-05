# R10 — File formats and export

Thread R10 · fills SPEC §11 · decisions D20 (and D2, D4, D6, D7, D14, D15) · 2026-12-05

## 1. Answer in 5 lines

1. Live 12 exports audio as **WAV / AIFF / FLAC at 16, 24 or 32-bit** plus optional **MP3 (CBR 320 only)**, with six dither choices, per-track/stem rendering ("All Individual Tracks", "Selected Tracks Only"), optional video, and **one MIDI clip at a time** as a Standard MIDI File. That is the whole D20 target, and it is small.
2. Codecs, all AGPL-3-compatible: our own Zig WAV/AIFF writer and dither, **libFLAC** (BSD), **LAME** (LGPL) for MP3, **libopus/libvorbis** (BSD) as extras, **r8brain** (MIT) or **libsoxr** (LGPL) for sample-rate conversion, **FFmpeg as an LGPL build without libx264** for video. Do not ship x264, fdk-aac or the GPL `flac` CLI.
3. `.als` is gzip-compressed XML (≈10× ratio) with a stable, readable structure: tracks → device chain → mixer + devices + main sequencer (arrangement, take lanes, session slots) → clips with warp markers and notes; automation points to parameters by numeric `AutomationTarget` id. Plug-in state is opaque hex (27 % of a big set).
4. Our clean-room reader (`experiments/R10-formats/als_dump.py`) parses **346 of 346** of Jorik's real sets (Live 12.0.5–12.2.7) and resolves automation to `Track/Device/Param`. Reading `.als` is low risk; **writing** `.als` that Live accepts is feasible only for a subset and must be checked by opening the result in Live.
5. Native format: a **`.3daw` folder** = one **Loro** CRDT document (R6's pick) + **content-addressed media** (BLAKE3, same hashes as iroh-blobs) + waveform summaries + a plain JSON index. Time is **integer ticks (705 600 per quarter note)**, entities live in maps keyed by ULID, ordering uses fractional indices.

## 2. Findings with sources

### 2.1 Live 12 export options (D20 target)

Source: Live 12 Reference Manual, *Managing Files and Sets*, §5.1 and §5.2 (<https://www.ableton.com/en/manual/managing-files-and-sets/>), plus Live 12 release notes (<https://www.ableton.com/en/release-notes/live-12/>). Option names are given so we match the *feature set*; our UI wording is our own (D6).

**Export Audio/Video** (File menu, Cmd+Shift+R)

| Group | Options in Live 12 |
|---|---|
| Rendered track | Main · All Individual Tracks (includes group, return and Main tracks) · Selected Tracks Only · any single track |
| Range | Render Start, Render Length (default: whole Set, or the current time selection) |
| Rendering | Include Return and Main Effects (off when Main is rendered) · Render as Loop (two passes so tails wrap to the start) · Convert to Mono · Normalize · Create Analysis File (`.asd`) · Sample Rate (rates below the Set rate are downsampled with the SoX resampler) |
| PCM | Encode PCM (default on) · File Type: **WAV, AIFF, FLAC** · Bit Depth: **16, 24, 32** (32 = float) |
| Dither | No Dither · Rectangular · **Triangular (default)** · POW-r 1 · POW-r 2 · POW-r 3 |
| MP3 | Encode MP3: **CBR 320 kbps, no other choice**; the encoder adds leading silence |
| Video | Create Video (needs video clips in the Arrangement and a PCM export) · Video Encoder (whatever encoders are installed) · Encoder Settings |
| Realtime render | Used only when External Audio Effect / External Instrument is in the Set: 10 s wait, Auto-Restart on drop-outs |

Export is disabled when both PCM and MP3 are off. The exact list of sample rates is not in the manual text. The usual 22.05–192 kHz set is assumed; R1 should confirm it from a screenshot.

**Other file outputs in Live 12**
- **Export MIDI Clip**: one clip → Standard MIDI File. No arrangement-wide or all-tracks MIDI export is documented. This is where we go beyond Live (§5).
- Save Live Set As / Save a Copy / Save as Template / Save as Default Set; Collect All and Save; Export as Pack (`.alp`). The Collect and Pack sections were not in the fetched text, so they are not verified.
- Bounce: 12.2 renamed Freeze/Flatten to **Bounce Track in Place / Bounce to New Track** (pre-mixer, post-FX). 12.3 adds **Bounce Group** and **Paste Bounced Audio**, plus **local stem separation** ("Separate Stems to New Audio Tracks", High Speed / High Quality). 12.4 (May 2026) adds "Separate Stems for Time Selection", a "Merge to Single Track" option, and stems that keep the source bit depth. Since mid-2026, single-track renders add the track name to the file name.
- Import (useful for the codec list): WAV, AIFF, AIFF-C, FLAC and Ogg Vorbis are read natively. MP3 and M4A (macOS) are decoded on import.

### 2.2 Codec and DSP libraries vs AGPL-3.0-or-later (D4)

Compatibility basis: FSF licence list (<https://www.gnu.org/licenses/license-list.html>). BSD, MIT, CC0, public domain, LGPL-2.1+ and GPL-2.0-or-later are all compatible. **GPL-2.0-only is not.**

| Need | Library | Licence (source) | AGPL-3 | Use? |
|---|---|---|---|---|
| WAV / AIFF / AIFF-C write + read | **own Zig code** | ours (AGPL) | ✔ | **Yes.** Simple formats; we need sample-accurate control, RF64/BWF for >4 GB, and our own dither. |
| WAV/AIFF/FLAC/Ogg/MP3 multi-format I/O | libsndfile | LGPL-2.1 (github.com/libsndfile/libsndfile) | ✔ | Prototype only (Audacity fork already links it, D3). Replace with Zig + direct codec libs. |
| FLAC | **libFLAC** | Xiph BSD-3 (`COPYING.Xiph`, github.com/xiph/flac) | ✔ | **Yes.** Do not ship the `flac` CLI (GPL). |
| FLAC decode | dr_flac | public domain / MIT-0 (github.com/mackron/dr_libs) | ✔ | Optional single-header decoder. |
| MP3 encode | **LAME** | LGPL (lame.sourceforge.io; COPYING is LGPL-2) | ✔ | **Yes**, dynamically linked. MP3 patents expired in 2017 (background knowledge, not re-checked here). |
| MP3 decode | minimp3 / dr_mp3 | CC0 / public domain | ✔ | **Yes** for import. mpg123 (LGPL-2.1) is the fallback. |
| Ogg Vorbis | libvorbis + libogg | BSD-3 | ✔ | Import (Live reads it); optional export. |
| Opus | **libopus**, opusfile, libopusenc | BSD-3 + royalty-free patent grant | ✔ | Export extra (beyond Live); also suits iroh preview streams (R6). |
| AAC / M4A | macOS AudioToolbox (system) | OS component | ✔ (system library exception) | Import on macOS like Live. **No fdk-aac** (FSF flags its licence). |
| Sample-rate conversion | **r8brain-free-src** | MIT (github.com/avaneev/r8brain-free-src) | ✔ | **Recommended**, or port it to Zig. Credit is requested in the docs. |
| Sample-rate conversion | libsoxr | LGPL (SourceForge lists v2; repo COPYING says LGPL-2.1+) | ✔ if 2.1+ | Alternative. This is the resampler Live uses. Confirm the exact LGPL version before use. |
| Sample-rate conversion | libsamplerate | BSD-2 | ✔ | Fallback. |
| Video mux/encode | **FFmpeg, LGPL build** (no `--enable-gpl`, no `--enable-nonfree`) | LGPL-2.1+ (ffmpeg.org/legal.html) | ✔ | **Yes**, dynamically linked, with platform encoders (VideoToolbox H.264/HEVC on macOS, Media Foundation on Windows) so the OS licence covers codec patents. |
| H.264 encode | libx264 | GPL-2.0-or-later + commercial | ✔ as licence, ✖ in plan | **No.** It forces a GPL FFmpeg build and carries patent-pool exposure. Platform encoders are enough. |
| Dither | own Zig code | ours | ✔ | Rectangular, TPDF, and noise-shaped TPDF. "POW-r" is a licensed algorithm and a trademark (D6). We offer our own noise-shaping curves under our own names. |
| MIDI files | own Zig code | ours | ✔ | SMF writing and reading is a few hundred lines. |
| Hashing for media | BLAKE3 (reference impl) | CC0 / Apache-2.0 | ✔ | Same hash as iroh-blobs (R6). |

Not checked here: libopusenc's exact licence file, and a pure-Zig FLAC library (none was found worth adopting).

### 2.3 `.als` structure (observed from real sets, clean-room per D2)

Corpus: 400 non-backup sets indexed on this Mac (Live 12.0.5 ×200, 12.2.7 ×194, 12.0.15 ×5, 12.1 ×1). Read in place, read-only. One small set was copied as the fixture.

**Container.** A gzip stream (magic `1f 8b`) holding UTF-8 XML with tab indentation and one element per line. Big sets compress about 10× (2.09 MB → 21.8 MB, 516 k lines). The root is `<Ableton MajorVersion="5" MinorVersion="12.0_12203" SchemaChangeCount="3" Creator="Ableton Live 12.2.7" Revision="…">`. `MinorVersion` holds the schema build (12.0.5 writes `12.0_12049`).

**Idioms.** Almost every scalar is `<Tag Value="…"/>`. Booleans are `true`/`false`, and gains are linear (1 = 0 dB). A Live `Id` is unique only among siblings. Globally unique are `AutomationTarget Id`, `ModulationTarget Id` and `Pointee Id`, all drawn from `LiveSet/NextPointeeId`. A writer must raise that counter. `LomId` and `ViewData` are view or runtime state.

**Tree (abridged).**
```
LiveSet
├─ Tracks/ {AudioTrack|MidiTrack|GroupTrack|ReturnTrack} Id=…
│   ├─ Name/{EffectiveName,UserName,Annotation}   Color   TrackGroupId (-1 = top level)
│   ├─ AutomationEnvelopes/Envelopes/AutomationEnvelope
│   │     EnvelopeTarget/PointeeId  → an AutomationTarget Id anywhere in the set
│   │     Automation/Events/{FloatEvent|BoolEvent|EnumEvent Time= Value=}
│   ├─ TakeLanes/TakeLanes/TakeLane/ClipAutomation/Events/{AudioClip|MidiClip}   (comping, Live 12)
│   ├─ Freeze, LinkedTrackGroupId, SavedPlayingSlot …
│   └─ DeviceChain
│       ├─ {Audio,Midi}{Input,Output}Routing/{Target,UpperDisplayString,…}
│       ├─ Mixer/{Volume,Pan,Speaker(on),Sends/TrackSendHolder/Send,CrossFadeState,…}
│       │     each parameter = {Manual, MidiControllerRange, AutomationTarget Id, ModulationTarget Id}
│       ├─ MainSequencer
│       │     Sample/ArrangerAutomation/Events/AudioClip        (audio track arrangement)
│       │     ClipTimeable/ArrangerAutomation/Events/MidiClip   (MIDI track arrangement)
│       │     ClipSlotList/ClipSlot/ClipSlot/Value/{AudioClip|MidiClip}   (session view)
│       ├─ FreezeSequencer (same shape: frozen audio)
│       └─ DeviceChain/Devices/<device>…
├─ MainTrack   (Live ≤ 11: MasterTrack). Mixer/Tempo, time signature as EnumEvent; main devices
├─ PreHearTrack, Scenes/Scene{Name,Tempo,IsTempoEnabled,TimeSignatureId,…}
├─ Transport{LoopOn,LoopStart,LoopLength,CurrentTime,…}
├─ Locators/Locators/Locator{Time,Name}, GroovePool, ScaleInformation, TuningSystems
└─ ~40 view-state elements (zoom, splitter, window state)
```

**Clips** (`AudioClip` / `MidiClip Time=` arrangement position in beats):
- Shared: `CurrentStart/CurrentEnd`; `Loop{LoopStart,LoopEnd,StartRelative,LoopOn,OutMarker}`; Name, Color, LaunchMode, LaunchQuantisation, FollowAction{…}, Grid, `Envelopes/Envelopes/ClipEnvelope` (clip automation and modulation), Disabled, ScaleInformation.
- Audio: `SampleRef/FileRef{RelativePathType,RelativePath,Path,OriginalFileSize,OriginalCrc}`, `DefaultDuration` (frames), `DefaultSampleRate`, `IsWarped`, `WarpMode` (0 = Beats … per-mode params GranularityTones/Texture, TransientResolution, ComplexPro…), **`WarpMarkers/WarpMarker{SecTime,BeatTime}`**: a piecewise-linear map from source seconds to clip beats, with at least 2 markers even when unwarped. Also `Onsets/UserOnsets`, `Fades{FadeIn/OutLength,…CurveSkew/Slope}`, PitchCoarse/Fine, SampleVolume (linear), HiQ.
- MIDI: `Notes/KeyTracks/KeyTrack{MidiKey}/Notes/MidiNoteEvent{Time,Duration,Velocity,OffVelocity,NoteId,(Probability,VelocityDeviation,ReleaseVelocity,IsEnabled)}`. Notes are grouped **by key**, and times are relative to the clip start. MPE lives in `Notes/PerNoteEventStore/EventLists`. Also BankSelect / ProgramChange, plus note-editor view state.

**Automation.** Each track keeps envelopes in its own `AutomationEnvelopes`, even for device parameters. Each envelope targets an `AutomationTarget Id`, and our reader resolves it by walking the tree (e.g. `8-Surge XT/Surge XT [VST3]/A Osc 1 Pitch`, 558 points). Every envelope starts with a "default" event at `Time="-63072000"`, which holds the value before the song begins. Plug-in parameters show up as `PluginFloatParameter{ParameterName,ParameterId,ParameterValue{Manual,AutomationTarget}}`, so only parameters Live has "configured" can be automated. Observed: time signature `EnumEvent Value="201"` = 4/4. This fits the encoding `(num−1) + 99·log2(den)` (hypothesis, checked on 4/4 only).

**Devices.** Built-ins appear by internal tag: `Reverb`, `Delay`, `GlueCompressor`, `AutoShift`, `OriginalSimpler`, `MultiSampler`, `PhaserNew`, `Chorus2`, `StereoGain`, `MidiVelocity` and so on. Every parameter carries its own `AutomationTarget`. Racks are `AudioEffectGroupDevice` / `InstrumentGroupDevice` / `MidiEffectGroupDevice` / `DrumGroupDevice` with `Branches/<…Branch>{Name, DeviceChain/<X>ToAudioDeviceChain/Devices, MixerDevice, ZoneSettings/BranchSelectorRange}` and `MacroControls.0..15` (the `.N` suffix is how Live serialises arrays). Racks nest. Elevator.als holds a 47-chain rack tree that the reader prints in full. Plug-ins are `PluginDevice` (VST2/VST3) or `AuPluginDevice` with `PluginDesc/{Vst3PluginInfo{Name,Uid/Fields.0..3,DeviceType,Preset/Vst3Preset/{ProcessorState,ControllerState} hex}|AuPluginInfo{ComponentType/SubType/Manufacturer FourCCs as ints,Name,Manufacturer,Preset/AuPreset/Buffer hex}}`. Plug-in state is opaque. It can be carried over byte for byte into our host (R5), because VST3 and AU use the same state formats in every host.

**Paths.** Media is referenced both relative to the project (`RelativePathType=1`, `RelativePath="../../stems_v4/01 kick.wav"`) and absolutely. Live Packs/Core Library items carry `LivePackName/Id`. Presets point to `.adv` files in the Core Library. The Core Library content is Ableton's: we resolve those references, but never copy or ship that content.

### 2.3b `.adg` rack presets (D25)

Only 2 `.adg` files and no `.alc` exist on this Mac: `LB Serum 2.adg` (LiveBridge user library, Live 12.4.5) and `Subs You Can Hear.adg` (a downloaded rack, Live 10.1.43). Both are read in place.
- Same container as `.als` (gzip + XML, `<Ableton MajorVersion="5" MinorVersion="12.0_12402" …>`). The body is **`GroupDevicePreset`** instead of `LiveSet`.
- `GroupDevicePreset/Device/<RackTag>` holds the rack's own parameters, macros (`NumVisibleMacroControls`, `MacroDisplayNames.N`, `MacroControls.N`) and **no `Branches`**. The chains live beside it in **`BranchPresets/<…BranchPreset>{Name, DevicePresets/*, MixerPreset, BranchSelectorRange, ZoneSettings}`**, plus `ReturnBranchPresets` for drum-rack returns.
- `DevicePresets` children are `AbletonDevicePreset{Device/<Tag>}` (built-ins: Operator, MultibandDynamics, AutoFilter, Eq8), `Vst3Preset{Name, Uid, ProcessorState, ControllerState, ParameterSettings}` / `AuPreset`, or a nested `GroupDevicePreset`. So a preset is "device + per-chain preset list", while a rack inside a set is "device with Branches". The importer needs both paths.
- `PresetRef` is either `AbletonDefaultPresetRef` or `FilePresetRef` (path to the source preset).
- `.alc` (clip files) were not available. Per the manual they hold a single-clip Live Set, so the `LiveSet` reader should cover them. This is untested.

### 2.3c Audio that Live exported (D25, black-box)

- Known Live 12 exports of Jorik's (e.g. `a new kind of sentence.wav`, which sits next to its `… Project` folder with a `.asd` made by "Create Analysis File") are **RIFF/WAVE PCM with a `JUNK` chunk before `fmt `** (`JUNK/fmt /data`). That is the reserve-space-for-RF64 layout, so a writer can switch to RF64 in place past 4 GB. Our WAV writer should do the same.
- Existing exports **cannot tell which dither Live used**. Music starts within a few samples, and nothing on disk records the dither setting. A sweep of about 5 600 audio files on the IORI drive shows only that the files come from many tools (LAME 3.99/3.100 and several FFmpeg `Lavf` builds). Encoder tags alone cannot show which MP3s Live wrote. **A controlled render from Live is needed** (§4, protocol ready).
- Side finding, data hygiene, not R10 work: **510 entries in `/Volumes/IORI/Desktop/sound/` are symlinks to themselves**, and the matching `~/Desktop/sound/*.wav` links point at them. Those files can't be opened at these paths. At least one (`aquarius.wav`) exists as a real file on Google Drive (`My Drive/sound/`). Nothing was changed.

### 2.3d Measured via LiveBridge, 2026-12-05

Live **12.2.7 Suite** on this Mac (the protocol in §4 assumed 12.4.5), driven by LiveBridge (A6) in a new, untitled
scratch set. Jorik's sets were never opened in Live. Renders are copied to `experiments/live-scratch/renders/`
(git-ignored).

**What LiveBridge cannot do.** These are limits of the Live API, not of LiveBridge:
- **Export Audio/Video**: no API at all. So the file types, bit depths, sample-rate list, the six dither choices, MP3
  leading silence and normalise behaviour **could not be measured**. The §4 dither protocol still needs File ▸ Export by
  hand (or computer use), about 10 exports.
- **Save / Save As**: no API. So no meter-change `.als` and no test `.alc` of our own could be written. The scratch set
  lives only in Live's temp project and must be discarded ("Don't Save") when Live quits.
- **Export MIDI Clip**: no API.

**What it could measure instead.**

*Live's recorder* (the bounce path: `live_record_resample` = Resampling / track input, the same path as Bounce):
- Format: **RIFF/WAVE, PCM 24-bit, 48 kHz, stereo**, with a **28-byte `JUNK` chunk before `fmt `** (`JUNK/fmt /data`).
  That is the same RF64-ready layout found in Live's exports (§2.3c). The bit depth follows Live's Record preferences.
- Placement: sample-exact. A click at sample 24 000 of the source lands at sample 24 000 of the file, and a quantized
  launch at bar 2 lands at sample 192 000 (60 BPM).
- **Quantisation to 24-bit is plain rounding, no dither.** A 1 kHz cosine at −125.9 dBFS (4.2 LSB amplitude) gives an
  error variance of **0.072 LSB²**, a span of ±0.45 LSB and a mean of +0.000 LSB. That is rounding: TPDF would be
  ≈ 0.25 LSB², and truncation would show a −0.5 LSB mean. **Digital silence stays exactly 0** (0 % non-zero samples).
  File: `renders/rec24-lowlevel.wav`.
- This describes the recorder, **not** Export's dither. The two may differ.

*Meter (time-signature) encoding, Q6.* Live can't save, so this was checked on the existing corpus instead (read-only,
same rule as §2.3):
- 351 sets under `~/Desktop`, `~/Music` and `/Volumes/IORI/Desktop`.
- `MainTrack/…/TimeSignature/Manual` is **201 in all 351**.
- Time-signature envelopes hold 326 events of 201 and **one event of 200** (`3l1.als`).
- Every scene's `TimeSignatureId` is 201 (2 808 scenes).
- 200 fits the hypothesis `(num−1) + 99·log2(den)` as **3/4**. But only one non-4/4 value exists, and its meaning
  wasn't checked in Live (that would need opening Jorik's set). **Still a hypothesis**, now with 2 consistent values
  instead of 1.

*`.alc` (clip files)*, read in place, structure only, nothing copied:
- No user `.alc` exists on this Mac. The only ones are the **350 Core Library MIDI clips** inside the Live app
  bundle. Note for Jorik: D25 covers files *we* create. These are Ableton's files, so this read goes slightly beyond
  D25's wording. Strike it if unwanted.
- Findings:
  - Container: gzip, `<Ableton MajorVersion="5" MinorVersion="12.0_12203" Creator="Ableton Live 12.2d1">`.
  - Body: a full **`LiveSet`** (NextPointeeId, Tracks, MainTrack, PreHearTrack, Scenes, Transport …) with exactly
    **one `MidiTrack`**. The clip sits in **Session slot 0**, and the track carries the **whole device chain** (e.g. an
    Instrument Rack with Wavetable and 10 effects).
- `als_dump.py` parsed **350 / 350** with no change. So an `.alc` is "a one-track Live Set", our `LiveSet` reader
  covers it, and an `.alc` *writer* is the generate-mode `.als` writer limited to one track.

*Related numbers for the exporter/engine* (from the same session, full table in R1 §4.1):
- PDC is sample-exact. Example: 736 samples of look-ahead, compensated to 0.
- Device latencies range from 0 (most) to 1536 samples (Spectral Resonator, Auto Shift).
- Gain-envelope events are stored as **linear amplitude** (0 dB = 1.0). Each segment carries a **cubic Bézier**
  `control_coefficients {x1,y1,x2,y2}` (straight = 0.5 ×4). This is how Live 12 represents curved automation. It
  matters for `.als` import: check whether the `.als` XML holds the same coefficients (look for curve attributes on
  `FloatEvent` in a set with curved automation).

### 2.4 `.als` read/write feasibility

- **Read (import):** feasible and low risk. Tracks, clips, notes, warp markers, mixer, automation, sends, groups, take lanes, scenes, locators, and third-party plug-ins with state all map. Ableton built-in devices cannot run in 3DAW. Import maps each one to our nearest device where one exists (Reverb, Delay, EQ Eight→our EQ, Glue/Compressor→our compressor, Utility→gain). Otherwise it inserts a **placeholder device** that keeps the original XML, so the device survives a round trip back to `.als`.
- **Write (export):** two modes. (a) **Patch mode**: the set was imported from `.als`, so we keep its original XML tree and patch only what changed (names, mixer, clips, notes, automation). This is lossless for everything we did not touch. (b) **Generate mode**: a new set is generated from scratch, with only third-party plug-ins and audio/MIDI. Generate mode needs an XML skeleton that Live accepts, and that skeleton must be produced by our own writer, not copied from an Ableton default set. It is accepted only after an automated "open in Live and read it back" check (LiveBridge MCP on a dev machine). Ids must be unique, and `NextPointeeId` must be greater than every id. Live's tolerance for missing elements is unknown, so this is an open question.

## 3. Options compared + recommendation

**Native project format**

| Option | Live co-edit (D14) | Diff / git | Large sets | Media | Verdict |
|---|---|---|---|---|---|
| A. Gzipped XML like `.als` | ✖ needs a separate CRDT anyway | poor | slow (21 MB XML) | paths | no |
| B. SQLite like Audacity `.aup3` (R2) | ✖ state ≠ CRDT ops | poor | good | in-DB blocks | no |
| C. JSON snapshot + separate CRDT | duplicate truth, drift | good | ok | paths | no |
| **D. `.3daw` folder: Loro doc + content-addressed media + JSON index** | ✔ the document *is* the CRDT (R6 uses Loro) | index/JSON export diffable | Loro snapshots are compact; shallow snapshots trim history | BLAKE3 blobs = iroh-blobs hashes | **recommended** |

**Musical time.** Live uses f64 beats. That is fine for one user, but a CRDT needs exact equality and stable keys. Recommend **i64 ticks at 705 600 per quarter note** (= 2⁶·3²·5²·7²). It represents 1/64 notes and triplet, quintuplet and septuplet grids exactly, and i64 covers about 4 million hours at 120 bpm. Audio-domain positions (warp markers, fades, sample offsets) are **source-sample frames** (i64) plus the source rate. Import converts Live beats to ticks by rounding, and the round trip is exact for every grid value above.

**Export codecs.** Recommend Zig-native PCM and dither, with libFLAC, LAME, libopus/libvorbis and r8brain behind a small Zig `Encoder` interface. This needs four C libraries, all permissive or LGPL. libsndfile stays only while the Audacity prototype is in use.

## 4. Experiment

**Built:** `experiments/R10-formats/als_dump.py` (stdlib Python, about 330 lines), a clean-room `.als` reader. It lists the version, tempo, scenes and locators. For every track it lists type, group, mixer and sends. It prints devices with nested rack chains, and plug-ins as `Name [VST3|AU]`. It lists arrangement, take-lane and session clips (file, rate, warp mode, warp markers, note count, `--notes` for every note), and track automation resolved to `Track/Device/Param`. `--json` gives a machine-readable dump, and that dump is the reference the future Zig importer is tested against. Fixture: `experiments/R10-formats/fixtures/taigidechted.als` (11.6 kB, one of Jorik's own Live 12.2.7 sets, no audio inside).

**Run:**
```sh
cd experiments/R10-formats
python3 -I als_dump.py fixtures/taigidechted.als
python3 -I als_dump.py --scan ~/Desktop/sound /Volumes/IORI/Desktop/sound
```

**Measured (MacBook, Apple Silicon, 2026-12-05):**
- Fixture: 4 tracks (2 audio, 2 return with Reverb and Delay), one recorded 48 kHz clip on the arrangement and in take lane 0, 2 warp markers, 189 automatable parameters.
- Sweep: **346 / 346 real sets parsed** (Live 12.0.5, 12.0.15, 12.1, 12.2.7) in 70 s. The 2 reported failures are a broken symlink, not a parse error. Totals: 4 264 tracks, 78 179 clips, 3 780 top-level devices, 373 automated parameters.
- Largest: `phonk_sort.als`, 82 tracks, 24 685 automatable parameters, 21.8 MB XML, parsed and dumped in **0.83 s**. Hex plug-in state is **27 %** of its XML.
- Automation resolution checked by hand: `kiki.als`, `8-Surge XT/Surge XT [VST3]/A Osc 1 Pitch`, 558 points over beats 214.6–938.2. `dead_fred.als`, `…/Saturn 2 [AU]/Band 2 Level`, 394 points.
- `.adg` (D25): the reader also dumps rack presets with their chains, devices, plug-ins and macro names. It works on both `.adg` files found (Live 10.1 and 12.4.5).
- **Dither probe** (D25), `experiments/R10-formats/dither_probe.py`: a black-box classifier for 16-bit exports.
  - Probe signal: a sync impulse, then a 997 Hz sine at −90 dBFS for 5 s, then 5 s of silence.
  - Per export it measures: error variance in LSB², error span, spectral tilt (energy above fs/4 vs below fs/8), and whether digital silence gets dither.
  - Verdict is one of: no dither, rectangular, TPDF, noise-shaped.
  - Self-test on synthetic renders: **4/4 correct**.

    | Synthetic render | Error variance (LSB²) | Tilt | Dither in silence |
    |---|---|---|---|
    | No dither | 0.06 | — | 0 % |
    | Rectangular | 0.13 | — | 0 % |
    | TPDF | 0.25 | — | 25 % |
    | Noise-shaped | 0.50 | +11.9 dB | — |

  - **Live protocol (not yet run):**
    1. Load the probe (`--make-probe`, 24-bit) on one audio track in Live 12.4.5. Warp off, track at 0 dB, nothing on the Main track.
    2. Export the Main track at 44.1 kHz / 16-bit six times, once per dither choice.
    3. Also export WAV 24/32, AIFF, FLAC and MP3 once each, for headers, encoder delay and the leading-silence length.
    4. Run `dither_probe.py` on every file.

    The POW-r results will only be recorded as measured noise-shaping curves for comparison. We do not copy that algorithm (D6).
- **LiveBridge run, 2026-12-05** (§2.3d): recorder format and quantisation measured; `.alc` structure checked (350/350 parsed); meter encoding checked against the corpus. Export and save are impossible through the Live API.
- Not done: `.als` **writing**, the Zig port, and the Export-dialog half of the render protocol (dither, formats). MIDI and audio export are spec only (§5).

## 5. Proposed SPEC text — §11 File formats & export

### 11.1 Native project format `.3daw`

#### Behaviour
A project is a folder `Name.3daw/` (a bundle on macOS) that the user saves, moves and shares as one item. "Save" never blocks: the CRDT document is written continuously (debounced 1 s, then fsync), so the app has no "unsaved changes" state. "Save a Copy" makes a full snapshot. "Collect & Share" writes a single-file `Name.3dawz` (zip, store-only) with all media. A shared session (D14/D15) uses the same document, so joining a session and opening a file are the same code path.

#### Data model
```
Name.3daw/
  project.loro        Loro snapshot (shallow, history trimmed by policy) — the source of truth
  updates/*.loro      append-only incremental updates since the last snapshot (compacted on open)
  media/<blake3>.<ext>  immutable, content-addressed audio/video/MIDI sources (= iroh-blobs hash)
  peaks/<blake3>.pk   waveform summaries min/max/rms at 256 and 65 536 frames/point (R2 idea)
  index.json          derived, human-readable: format version, app version, tempo, track list,
                      media manifest (hash → original name, frames, rate, channels). Never read as truth.
  exports/            default export destination (not synced)
  local/              per-user, not synced: view state, window layout, presence prefs, undo cursors
```
Document schema (Loro containers; all entities are maps keyed by ULID, ordering uses fractional-index `sort` strings, R7's rack model is embedded as is):
```
root{ format: 1, tempo_map{points:Map<Id,{tick,bpm,curve}>}, meter_map{points:Map<Id,{tick,num,den}>},
      tracks: Map<TrackId, Track>, scenes: Map<SceneId,{name,sort,tempo?,meter?}>,
      locators: Map<Id,{tick,name}>, main: Track, media: Map<Blake3,{name,frames,rate,channels}> }
Track{ kind audio|midi|group|return|main, name, color, sort, parent?: TrackId,
       mixer{ volume, pan, mute, solo, sends: Map<ReturnId,{amount,pre}> , output },
       rack: Rack (R7), clips: Map<ClipId, Clip>, lanes: Map<LaneId,{sort,name}> (takes),
       slots: Map<SceneId, ClipId>, automation: Map<ParamRef, Envelope> }
Clip{ kind audio|midi, lane?, tick, length, offset, loop{on,start,end}, name, color, gain, mute,
      audio?{ media: Blake3, warp{mode, markers: Map<Id,{frame,tick}>}, fades{in,out,curves}, pitch },
      midi?{ notes: Map<NoteId,{tick,dur,key,vel,rel_vel,prob,enabled, expr?}> },
      envelopes: Map<ParamRef, Envelope> }
Envelope{ points: Map<Id,{tick,value(normalised f64),curve}> }   ParamRef = "<nodeId>/<paramId>"
```
Conflict rules follow R6/R7: scalar fields are LWW registers, maps merge by key, and deletes are tombstones. Notes and automation points are map entries keyed by id, never list indices, so concurrent edits never shift each other. Time is **i64 ticks, 705 600 per quarter note**. Audio-domain positions are source frames.

#### Engine
The engine never reads the file. It receives an immutable compiled snapshot of the document (R3's lock-free graph swap). Export renders use the same offline-render path as the engine (R3), so an export always matches playback, sample for sample.

#### MCP
`project.open/save_copy/collect`, `project.get_doc` (JSON view), `project.media.list`, `import.als`, `export.als`, `export.audio`, `export.midi`. Every option in 11.3 is an argument, so MCP and UI cover the same set (D13).

#### Tests
Round trip: doc → snapshot → doc must be identical. Two-peer merge golden test (with R6). Media hash check on open. Corpus test: every `.als` in the fixture corpus imports without error.

### 11.2 Ableton `.als` interop (D20)
- **Import**: gunzip and stream-parse the XML. Map tracks, groups, returns, mixer, sends, arrangement/take/session clips, notes (incl. probability, velocity deviation, MPE), warp markers (`SecTime`→frames, `BeatTime`→ticks), fades, automation (resolved via `AutomationTarget` ids), locators, scenes, tempo and meter automation. Third-party VST3/AU plug-ins load with their saved state blobs (R5). Ableton built-in devices map to the nearest 3DAW device where one exists, otherwise to a **placeholder** that keeps the source XML. Media is hashed into `media/`. Missing files go to a relink list. Ableton Core Library content is never copied.
- **Export**: *patch mode* for sets that came from `.als` (the original tree is kept and patched, lossless for untouched parts). *Generate mode* for native projects (third-party plug-ins plus audio/MIDI only; our devices are rendered to audio or left out, and the user is warned). Generated sets must pass "open in Live and read back" in CI on a dev machine before the feature ships.
- Reference implementation and golden data: `experiments/R10-formats/als_dump.py --json`.

### 11.3 Audio export (Live 12 parity + more)
| Option | Values | Note |
|---|---|---|
| Source | Main · All tracks individually (incl. groups, returns, main) · Selected tracks · one track · **Stem groups** (user-defined bundles, beyond Live) | file name = `<project>-<track>` |
| Range | Start, length (default whole project or time selection), **Render as loop** (tail wraps to start) | |
| Processing | Include returns + main FX (per-track renders) · Mono · Normalize (peak, or **LUFS target**, beyond Live) · write peaks file | |
| Sample rate | 22.05, 32, 44.1, 48, 88.2, 96, 176.4, 192 kHz | SRC: r8brain (or soxr) |
| PCM | WAV (RF64 when > 4 GB, BWF timestamp), AIFF, FLAC · 16 / 24 / 32-float bit | own Zig writers + libFLAC |
| Dither | none · rectangular · triangular (default) · three noise-shaped levels (our own curves and names, D6) | only when reducing bit depth |
| Compressed | MP3 (LAME; CBR 320 default, plus CBR/VBR choice, beyond Live) · Opus · Ogg Vorbis | |
| Video | when video clips exist: FFmpeg (LGPL build) with platform H.264/HEVC encoders, audio muxed as AAC (platform) or PCM | no x264 |
| Realtime | forced realtime render when external hardware I/O devices are in the graph | |
| Bounce | bounce track/group in place, bounce to new track, paste bounced audio | same render path |
Every render passes a golden test against the engine's playback. Null test: render minus playback ≤ −140 dBFS before dither.

### 11.4 MIDI export (beyond Live)
Clip → SMF type 0 or 1. Selection of clips → one SMF. **Arrangement → SMF type 1 with one track per MIDI track**, plus tempo and meter maps and locators as markers. PPQ 960 (ticks are rounded, and a warning is shown when rounding changes a note). MPE is written as per-note channels.

## 6. Open questions / new decisions needed
1. **Video export scope**: video exists in Live (D20 says "every format"). That pulls FFmpeg into M2+. Proposed: yes, LGPL FFmpeg with platform encoders only. *Decision needed.*
2. **`.als` generate mode** needs a Live install in CI (dev machine only) to validate. Is that acceptable as a manual/nightly gate? Is `.als` export M2 or later?
3. **Stem separation** (Live 12.3+): it is an ML feature, not an export option. Out of D20 scope unless Jorik says otherwise. Candidate: Demucs (MIT code; check the model weights' licence). New decision if wanted.
4. libsoxr licence version (LGPL-2.0 vs 2.1+) must be confirmed before choosing it over r8brain.
5. History policy for `project.loro`: keep full history (true per-user undo across sessions) vs shallow snapshots (smaller files). Coordinate with R6.
6. Time-signature EnumEvent encoding: now consistent on two values. The whole corpus has 201 (4/4) plus one 200 (3/4 by the hypothesis), §2.3d. It is still unproven, because LiveBridge can't save a set. To close it: in a scratch set, add scene signatures 3/4, 5/8, 7/8, 6/8, 12/16 and **save it by hand** (⌘S into `experiments/live-scratch/`). Then `als_dump.py` shows the values. That takes 2 minutes of Jorik's time.
7. D25 render protocol: **LiveBridge can't export or save** (no Live API for either), so on 2026-12-05 it measured only the recorder (24-bit rounding, no dither, `JUNK` layout) and the `.alc` structure (§2.3d). The six dither choices, WAV 32/AIFF/FLAC/MP3 headers and MP3 leading silence still need about 10 File ▸ Export runs, by hand or by computer use with Jorik's OK. Probe: `dither_probe.py --make-probe`. Note that this Mac runs Live 12.2.7, not 12.4.5.
8. Should `.alc` export (one-track generate mode) ship with `.als` export? It is nearly free once generate mode exists (§2.3d).
9. Curved automation: Live 12 stores a cubic Bézier per segment (`control_coefficients`). Where that sits in the `.als` XML, and how it maps to our `curve` field in `Envelope.points`, is still to check, together with R1's A3 on Live ≥ 12.3.
