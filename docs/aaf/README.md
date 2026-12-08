# AAF exchange (Pro Tools and other editors)

Decisions: A54/A55 (AAF written in Zig from the AMWA specs, pyaaf2 as a reference only), D71
(exchange order: .als, then FL, then Pro Tools AAF), D2/D25 (clean-room). Research: R20
(`docs/research/R20-pro-tools.md` §4, branch `claude/r20-pro-tools-b238ff`).

| File | What it does |
|---|---|
| `src/io/cfb.zig` | Compound File Binary (structured storage) reader + writer, from [MS-CFB] |
| `src/io/aaf_store.zig` | AAF stored format: object graph ⇄ compound file (properties streams, strong/weak references, sets, index streams, data streams) |
| `src/io/aaf.zig` | Pro Tools subset of the AAF object model: `exportAaf`/`render`, `importAaf`/`importAafBytes`, `validate`, `dump`, `inspect` |
| `src/io/aaf_test.zig` | Round trips on generated projects, crossfade import, validator rules, damaged files, URLs |

User surface:
- MCP: `project_export_aaf {path, embed=true}`, `project_open_aaf {path, folder?}`.
- ⌘K: "Import AAF", "Export AAF with audio", "Export AAF linked to media". Type `aaf /path/x.aaf`,
  `export /path/x.aaf` or `export linked /path/x.aaf`.
- Dropping a `.aaf` file on the window imports it.

## What is carried

| 3DAW | AAF (as written) | Back into 3DAW |
|---|---|---|
| Project | one CompositionMob (the sequence), edit rate = project sample rate | ✓ |
| Audio track (main playlist) | TimelineMobSlot, SlotName = track name, Sequence of Filler / SourceClip / Transition | ✓ |
| Clip position, length, source offset | SourceClip → MasterMob → file SourceMob (StartTime, Length) | ✓ sample-exact |
| Media | embedded: PCMDescriptor (24-bit) + EssenceData; linked: WAVEDescriptor + NetworkLocator `file:///…` (ContainerDef External) | embedded → WAV; linked WAV/AIFF copied (also found next to the .aaf or in `Audio Files/`) |
| Fade in / out + shape | Transition + OperationGroup MonoAudioDissolve, Level VaryingValue sampled from the curve, TaggedValue `3DAW FadeShape` | ✓ (shape from our tag, else linear) |
| Crossfade (other editors) | — | cut at the CutPoint, a fade on each side |
| Clip gain (static) | OperationGroup MonoAudioGain, Amplitude ConstantValue (Rational) | ✓ |
| Clip gain envelope (A54) | MonoAudioGain, Amplitude VaryingValue (static gain folded in), linear interpolation | ✓ as points (the same gain; the static/envelope split may differ) |
| Track volume / pan | MonoAudioGain / MonoAudioPan around the Sequence (constants) | ✓ |
| Markers | EventMobSlot of DescriptiveMarkers (Position, Comment = name, TaggedValue `Comment`) | listed in the import report: 3DAW has no marker model yet (G2) |
| Tempo, beats per bar | TaggedValues `3DAW Tempo`, `3DAW BeatsPerBar` on the CompositionMob | ✓ (other files: 120 BPM, positions are kept in samples) |
| Clip names | TaggedValue `3DAW ClipName` on the SourceClip (else the source mob's name) | ✓ |

Not carried, and reported line by line on export: plug-ins and native devices, sends and returns, group
tracks, MIDI tracks (use Export MIDI), alternate playlists (main only), automation lanes,
modulators, warping (clips are written at their unwarped speed), mute/solo. Overlapping clips are
cut (the later clip wins).

## Structure (export, abridged)

```
Root (CLSID b3b398a5-1c90-11d4-8053-080036210804; CFB header CLSID = 4K signature 0d010201-0200-0000-060e-2b3403020101)
  MetaDictionary-1          (empty: baseline classes only, see "Risks")
  Header-2                  ByteOrder 4949, Version 1.2, ObjectModelVersion 1, OperationalPattern EditProtocol
    IdentificationList      3DAW / 3DAW / 0.1
    Content-3b03
      Mobs-1901 {key MobID}
        CompositionMob "Song"           UserComments: 3DAW Tempo, 3DAW BeatsPerBar
          TimelineMobSlot 1 "Kick"      EditRate 48000/1
            OperationGroup MonoAudioGain (track volume) → OperationGroup MonoAudioPan → Sequence
              Filler, Transition(MonoAudioDissolve, Level), SourceClip, Transition, Filler, …
              OperationGroup MonoAudioGain(Amplitude) → SourceClip      (clip gain)
          EventMobSlot "Markers"        Sequence of DescriptiveMarker
        MasterMob "kick"                slot 1: SourceClip → file SourceMob slot 1
        SourceMob "kick"                PCMDescriptor | WAVEDescriptor+NetworkLocator
      EssenceData-1902 {key MobID}      Data-2702 = interleaved 24-bit PCM
    Dictionary-3b04         DataDefinitions (Sound, LegacySound, DescriptiveMetadata), ContainerDefinitions
                            (External, AAF), OperationDefinitions (gain, pan, dissolve as used),
                            InterpolationDefinitions (Linear)
  referenced properties     weak-reference paths (Header/Dictionary/DataDefinitions, …)
```

`aaf.inspect(bytes)` returns the full tree as text plus the validator's findings. `aaf.validate`
checks:
- every weak reference resolves;
- set keys are present, the right size and unique;
- Transitions are never first or last, never adjacent, and never longer than their neighbours;
- Sequence Length = sum of components − transitions;
- OperationGroup inputs have the group's length;
- required properties of Header, mobs, slots, components and PCMDescriptor are present;
- SourceClips point at existing mobs and slots;
- EssenceData belongs to a SourceMob.

Every exported file is checked in the tests.

## Tests (no real Pro Tools files yet)

`zig build test-io` (part of `zig build test`):
- `cfb`: round trips with both sector sizes, sibling trees checked as red-black trees, DIFAT for files larger than about 7 MB, and fuzzing with corrupted bytes.
- `aaf_store`: graph round trip (data, strong refs, vectors, sets, weak refs, streams, UTF-16 text).
- `aaf`: a generated project (two tracks, butted clips with fades of three shapes, static gain,
  an envelope, track gain/pan, an alternate playlist, a group, an empty track, a stereo file with a
  space in its name) is exported embedded and linked. Each file is validated and imported again,
  and the test compares positions, lengths, offsets, fades, gain, the envelope, markers and media
  samples (bit-exact).
- Further tests: 512-byte sector files; the validator catching a broken graph; a crossfade import; 200 randomly damaged files imported without a crash; `file://` URL encoding and decoding.

## Risks to check against real files

These need real exports before we can claim Pro Tools compatibility:

1. **Empty MetaDictionary.** We write no class or type definitions; pyaaf2 writes the whole baseline model. The AAF SDK/Avid may require at least the definitions of the classes used. Fallback: write the baseline ClassDefinitions/TypeDefinitions for the classes above (about 40 classes) from the object spec.
2. **ParameterDefinitions omitted.** Parameters name their definition by AUID only, as the spec allows. Some readers may look the definition up in the Dictionary. Fallback: add the ParameterDefinitions (Amplitude, Pan, Level), each with a weak ref to its TypeDefinition, which then also needs fallback 1.
3. **Parameters as a set keyed 0x1B01 by Definition.** This follows pyaaf2, which mirrors Avid files. The object spec calls it a vector.
4. **Linked media uses ContainerDef External.** pyaaf2 uses ContainerDef AAF for linked WAV, and Pro Tools may expect that.
5. **Clip gain above +12 dB and envelopes.** Pro Tools imports only static clip gain from AAF ("Import Clip Gain"). Envelopes may arrive as volume automation or be ignored (R20 §4.1).
6. **Fades.** Pro Tools exports render fades into media. On import it may or may not rebuild dissolve transitions as fades.
7. **Pro Tools-specific padding.** "Sample accurate edit" padding clips and rendered fade clips from Pro Tools exports are imported as ordinary clips. LibAAF has heuristics for both; we have not added any yet.

## Public test files to request (needs Jorik's OK: name, source, size)

Nothing has been downloaded. These are the files that would validate the reader against real
Pro Tools, Media Composer, Premiere and Resolve output, and give the writer known-good structures to
compare against. Sizes are from the GitHub API (2026-12-08).

**LibAAF test set** — https://github.com/agfline/LibAAF/tree/master/test/aaf (GPL-2.0 repository:
use as test inputs only, keep them out of our tree, e.g. in an untracked `tests/aaf-samples/`).

| File | Bytes | Why |
|---|---|---|
| `PT_PCM_Internal.aaf` | 371 712 | Pro Tools, embedded PCM: the embedded import path |
| `PT_WAV_External.aaf` | 299 520 | Pro Tools, linked WAV: locator and URL handling |
| `PT_WAV_ExtehcrfPFTBxvdzJCBB.wav` | 153 844 | the media the linked files point at |
| `PT_WAV_External_same_directory.aaf` | 285 696 | relative media lookup next to the .aaf |
| `PT_WAV_External_sub_directory.aaf` | 285 696 | media in a sub folder |
| `PT_Fades.aaf` | 713 728 | Pro Tools rendered fades (risk 6/7) |
| `PT_Fades_no_handles.aaf` | 713 728 | the same without handles |
| `PT_Audio_Levels-noEMCC-noExpTracksAsMultiChannel.aaf` | 401 408 | clip gain and volume automation as Pro Tools writes them |
| `PT_Multichannel_stereo_multi_source.aaf` | 336 384 | stereo tracks (multi-mono sources) |
| `PT_Multichannel_5.1_multi_source.aaf` | 435 712 | surround layout |
| `PT_UTF8_EssencePath.aaf` | 300 032 | non-ASCII media paths |
| `PT_lang_ja.aaf` | 358 912 | non-Latin names |
| `MC_Markers.aaf` | 417 792 | Avid markers (risk: marker naming) |
| `MC_Fades.aaf` | 544 768 | Media Composer dissolves (real transitions) |
| `MC_Clip_Mute.aaf` | 397 312 | clip mute (not modelled yet) |
| `MC_TC_29.97_DF.aaf` | 409 600 | video-rate edit units (non-audio edit rates) |
| `PR_Fades.aaf` | 363 008 | Premiere fades |
| `DR_Markers.aaf` | 208 896 | Resolve markers |

Total for the 18 files: 6 997 748 bytes (about 7.0 MB).

**pyaaf2 test files** — https://github.com/markreidvfx/pyaaf2/tree/master/tests/test_files (MIT).

| File | Bytes | Why |
|---|---|---|
| `empty.aaf` | 184 320 | a minimal valid file as pyaaf2 writes it (MetaDictionary contents, risk 1) |
| `sector_size_512.aaf` | 327 168 | the 512-byte sector variant |
| `test_file_01.aaf` | 2 318 336 | a larger real-world edit (Avid) for the reader and validator |

Total: about 2.8 MB.

Better still: one AAF exported by Jorik's own Pro Tools from a small session, embedded and linked, with
Session Info as Text from the same session. That would let us check the round trip directly in Pro
Tools (import our AAF with Import Session Data, then export it back).

## Next steps

- Run the reader and validator over the files above, and fix risks 1–7 against them.
- Clip mute, multichannel (multi-mono) tracks, volume automation lanes ↔ AAF volume automation,
  pan automation.
- Markers into the project once the marker model exists (G2).
- Rendered-fade and padding heuristics for Pro Tools imports.
- Merge Session Info as Text (R20 `experiments/R20-pro-tools/ptinfo.py`) for markers, comments and
  plug-in names.
