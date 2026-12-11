# Native instruments

3DAW ships three instruments of its own: **Sampler**, **Drum Rack** and **Specimen** (the Alien
Studio synth, D65/D78). Clean-room (D2/D6/D25): feature sets of the classic instruments, our own
DSP, names, layout and look.

Each one is a device kind on the native-FX path (`core.fx` param tables), so it gets automation,
modulation, MCP param tools, collab sync, undo and the generic param columns for free. It sits at
chain index 0 as the track's instrument (`Device.instrument`).

| | Sampler | Drum Rack (Sampler Rack) | Specimen |
|---|---|---|---|
| Kind | `sampler` | `drums` | `specimen` |
| Params (`fx.*`) | 27: volume, pan, transpose, fine, amp ADSR, vel→amp, filter type (off, LP 12 SVF, LP 24 ladder, HP 12, BP 12), cutoff, resonance, filter env + ADSR, key track, vel→filter, pitch env + decay, glide, mode (poly/mono/legato), voices, round robin (off/cycle/random), slide→filter, pressure→amp | 3 global (volume, transpose, vel→amp) + 16 per pad (`fx.pad`) | 24: volume, morph, mutate, grow, seed A/B, wave, FM, noise, cutoff, resonance, ADSR, LFO rate/depth/target, unison, detune, glide, voices, width, transpose |
| Data | `Zone`s (key × velocity range, root, round-robin slot, gain, tune, start/end, loop points, crossfade) | 16+ `Pad`s (note, name, choke group 1–16, mute, solo, chain params) + one or more zones per pad | none: the sound is the seed |
| Voices | 32 | 32 | 16, up to 7 unison each |

## Model

- `Zone` and `Pad` are project entities on the device's track (`Track.zones`, `Track.pads`).
  They are saved in the project file, synced by collab (kinds `zone` and `pad`, Rust validator
  included) and fuzzed in the two-peer test.
- Commands: `add_zone`, `edit_zone`, `remove_zone`, `add_pad`, `set_pad`, `set_pad_param`,
  `remove_pad`. `set_instrument {kind}` puts a native instrument on a track. A new drum rack gets
  16 pads, C1 (36) upward.
- Pad indices are never reused, because zones point at them.
- Pad params are automation targets: `ParamAddr{ owner = pad id, param }`. The engine target is
  `.pad`.
- A loop crossfade must fit inside the loop and before it (`validZone`).

## Engine (`src/dsp/inst.zig`, `src/engine/fx.zig`)

- **Inputs.** Notes, MPE expression (tuning, pressure, brightness, pan per note), CC 64 (sustain),
  CC 123 and raw live MIDI reach the instrument through the engine's note scheduler, like a
  plug-in instrument.
- **Determinism.** Coefficients refresh on a 16-sample song grid, never on block boundaries.
  Per-note randomness (D125: the Sampler's random round robin, Specimen's noise and unison phases)
  is seeded from a hash of the note's start tick (on a 1/960-quarter grid), its key and the device
  id, never from a running RNG or the note id. Two instances with the same notes still differ; the
  same notes rewritten with new ids sound the same. The specimen LFO is a function of the song
  sample. So realtime, offline, Render-dialog, frozen and bounced output are bit-identical,
  single-threaded and with 4 workers, at any block size (`src/engine/inst_tests.zig`,
  `src/engine/specimen_seed_tests.zig`, `docs/tests/specimen-seed/report.md`).
- **No locks or allocation on the audio thread.** Voice state is created on the control thread;
  zones are slices into the immutable media store.
- **Pad sends A/B** go to the project's first and second return tracks, post-fader. They are
  compiled as extra `SendC` entries that read the instrument's pad-send buffers.
- **Readouts.** Each instrument publishes three values (`FxBox.gr`, reaching the UI as
  `Status.fx_gr` and MCP as `instrument_readout`):
  - sampler: level, sounding voices, last key;
  - drum rack: level, last pad hit;
  - specimen: level, spectral centroid in Hz (derivative estimator), LFO.

## Specimen synth

- **Specimen.** A specimen is a seeded `core.genome.Genome`: two 16-harmonic frames (the
  "wavetable"), FM ratio and index, noise colour and level, filter character, envelope scaling,
  LFO shape, growth rate and drift.
- **Voices.** Each voice sums the harmonics with a Chebyshev recursion (one sin and one cos per
  sample), phase-modulated by a sine modulator. Harmonics are band-limited, and the output goes
  through a TPT state-variable low-pass.
- **Morph** blends specimen A into B.
- **Mutate** bends the genome along a direction fixed by the two seeds, so the same amount always
  gives the same sound.
- **Grow** makes each note start small (fundamental only, low FM index, more noise) and grow over
  its life.
- **Orb controls.** On the device panel's orb, drag left/right for Morph and up/down for Grow;
  Shift + up/down is Mutate. In Alien Studio the organism editor grows the specimen: its params
  are the genome, and the seeds are stepped genes, so breeding finds new specimens.
- **Live orbs.** The device panel orb and the organism's LIVE orb read only engine values:
  - size = output level;
  - core colour = spectral centroid;
  - swirl = LFO.

## Presets and samples (`src/app/inst_ctl.zig`)

- **Factory presets** (no sample files ship; their samples are generated and written once into the
  project's media):
  - drum rack: Alien Kit, Crushed Kit;
  - sampler: Glass Keys, Sub Pluck, Breath Pad;
  - specimen: Seedling, Bloom, Xeno Bass, Coral Pad.
- **User presets** are JSON in `~/Library/Application Support/3DAW/instrument-presets/<kind>/`.
  Samples are referenced by absolute path, not copied.
- **Loading a preset** is one undo step.
- **Adding samples.** `instrument_sample_add`, or dropping audio files on the zone map or a pad,
  imports each file once per project: a file with the same name and bytes reuses the existing
  media. Several files dropped on a pad fill that pad and then the next ones.
- **Step sequencer.** On a drum-rack track its rows are the pads, labelled with the pad names.

## MCP

- `instrument_set {track, kind}` puts a native instrument on a track; `fx_set_param` sets its
  params; `zone_*` and `pad_*` edit zones and pads.
- `instrument_sample_add`, `instrument_preset_list`, `instrument_preset_load`,
  `instrument_preset_save` and `instrument_readout` handle samples, presets and live values.
- `engine_advance {samples}` runs the engine silently in a headless app (`--no-audio`), so meters
  and readouts move without speakers.
- ⌘K: "Instrument: Sampler / Drum Rack / Specimen on the selected track", and
  "preset <name>" to load a preset.

## Tests

- **dsp:** pitch from root; release; block-size independence for the sampler and the specimen;
  loop crossfade; round robin; pads, choke and sends; genome stability; growth brightening;
  readouts.
- **engine:** offline equals realtime (1 and 4 workers, odd blocks) with the RT tripwire checked;
  pad send reaches the return; pad-gain automation.
- **core, io, collab:** project-file round trip; two-peer fuzz over every new command (245
  rounds); pads as parameter owners.
- **ui:** pads (select, audition, pad-chain drag, choice, file drop); zone map tree; specimen orb
  readouts and drag; step rows named after pads.
- **app flow over MCP:** all three instruments; one media per file; factory and user presets;
  undo; render; save and reopen.
- **Screenshots:** `docs/ux/shots/instruments/` (Classic: drums, sampler, specimen; Alien Studio:
  specimen + organism).

## Assumptions (to confirm)

- **A-I1** Instruments are device kinds on the native-FX path, not internal CLAP plug-ins (same
  state, automation and collab path as the built-in FX).
- **A-I2** Pad sends A/B go to the first and second return tracks of the project, post-fader.
- **A-I3** Drum pads are one-shot by default: note-off is ignored (a pad in Gate mode releases on it, see [sampler-rack.md](sampler-rack.md)). A choke (or the decay) ends a pad, and
  Release is the choke fade.
- **A-I4** The per-pad "own FX" is a fixed chain (filter, drive, crush, pan, gain, sends), not an
  arbitrary device chain per pad.
- **A-I5** Factory samples are synthesised, so no third-party sample content ships (D34-safe).
- **A-I6** Media is append-only, so samples generated by a preset load that was later undone stay
  in the project folder.

## Gaps / follow-ups

- **Export as VST3/AU/CLAP** (D71) is not done. The `fxplug` wrapper has no note ports, and a
  plug-in build would need its own sample store.
- **Waveform editor.** No waveform view for setting zone start/end/loop: use MCP `zone_edit` or
  the defaults. No auto-mapping of a folder by detected pitch.
- **Per-pad device chains** with arbitrary devices, and pad choke-group editing in the UI (MCP
  `pad_set` only).
- **Specimen** has no oversampling (high FM index may alias), and no drag-and-drop of specimens
  between organism and device.
