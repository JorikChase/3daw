# Native instruments

3DAW ships its own instruments: **Sampler**, **Drum Rack**, **Specimen** (the Alien Studio synth,
D65/D78) and **Synth Station** (D194, a full modular synth on an open-source engine: see
[synth-station.md](synth-station.md); the rest of this page is about the first three). Clean-room (D2/D6/D25): feature sets of the classic instruments, our own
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

### Specimen Lab (D142, `src/ui/lab_ui.zig`)

The browser Specimen prototype's ideas, ported clean-room onto this genome. Every control is a
Specimen param (index 24 on, `core.fx.specimen`), so it is undoable (R27), saved, automatable
and rendered the same live, offline and in the CLAP build (D125/D128). Every one is inert at 0,
which is what a project saved before D142 holds, so old Specimens sound bit-identical (a
fingerprint test in `src/dsp/inst.zig` pins this).

- **DNA, three bands** (`core.genome.dna`). There are 12 normalised genes:
  - Envelope & Motion: Attack, Decay, Growth Rate, LFO Shape, Drift.
  - Oscillator & FM: Tone (a tilt of both harmonic frames), FM Ratio, FM Index, Noise, Noise Colour.
  - Filter: Cutoff, Resonance.

  A DNA edit is an offset (−1..1) on top of what the seeds grow. The Lab shows one band's genes
  at a time. **Gene Locks** (a bit per gene) pin a gene against Mutate, branch growth and
  breeding.
- **Branches** (per-note evolution). There are 12 fixed directions from Seed A, partly made
  distinct from each other; each moves every gene at once, which is the gene coupling. A note
  picks its branch by one of these modes:
  - Key: its pitch class.
  - Velocity: soft notes take the least grown branch, hard notes the most grown.
  - Key range: 12 zones from C1.
  - Layered: the 4 most grown branches together.

  **Grow All** sets how far the branches have grown.
- **Atonality, the guardrail.** At 0 the FM ratio stays on the harmonic half-step lattice even
  after DNA edits, branches or breeding move it. By 0.85 it slides free. Each note also detunes
  (±21 ct · a²) and swoops in, seeded by (tick, key).
- **Stars.** Two signal generators (Sine, Ticks, Gate, Ramp, Chaos, Euclid) on the branch ring,
  each modulating Cutoff, FM or Growth. Their output is a function of song time. A star reaches
  only the branches inside its range ring; drag the R handle to resize the ring.
- **Routes (D164 phase 2).** 16 slots of (source, gene, depth), params 58–105 (devices hold 128
  params; projects and slots saved with 64 load unchanged). Sources: Star I, Star II, Velocity,
  Key, Pressure, Mod wheel (CC 1), Note dice (seeded per note, D125) and Branch growth. Each note
  gets its own genome on the 16-sample control grid: a route adds depth × source to its gene;
  locked genes hold. With no slot set (source Off or depth 0) routing is skipped, so older
  Specimens render bit-identically (fingerprint test in `inst.zig`).
- **The three looks (D164).** The Lab's look chips open Observatory, Greenhouse or Athanor
  (`src/ui/specimen_proto*.zig`); "< Classic" returns. Each look has six screens: genome, helix,
  network, learn, journey and rack. These edit the device, one undo step per click, each with a
  History name:
  - locks (`add_route` / `remove_route` for routes);
  - Learn: Drop learns the selected audio clip, else the project's first. It is a deterministic
    fit of the 12 genes from the sample's summary analysis, `learn_specimen`. Athanor pours it in
    and Stir steps 45 % toward it, `brew_stir`;
  - Athanor's herbs push the genome along a branch direction by the Grind amount, `brew_herb`;
  - Empty clears the DNA edits, `brew_empty`;
  - Bottle stores the first free snapshot slot.

  Still view state for now: the rack, the brew map's path and the journey steps.
- **Getting to the looks (D164 round 2).**
  - The Lab's header has Classic, the three looks, the look's screens and Large.
  - Right-click in the Lab: the looks, the Athanor journeys, Next look and Large.
  - ⌥⇧⌘Y: the next look.
  - ⇧Space palette: "Specimen: …".
  - The look last used is saved with the workspace prefs (`specimen_look`, `specimen_journey`),
    and a new Specimen opens in it.
  - Screens draw at 1040 × 600 pt and scale to a smaller panel (`Emitter.ts` scales the text).
- **Float onto MIDI (D165).** Makes a new MIDI track ("Bottle N") whose Specimen carries the
  bottle's snapshot slot, and copies the Specimen's first clip and its notes, in one undo step
  (`float_onto_midi`). The shop counter's Serve bottles and floats the brew toward the order
  (`serve_order`). The route depth dial drags the selected route's depth.
- **Add a Specimen (D177 J5).** With no MIDI track selected, the Lab's "Add a Specimen" makes a
  MIDI track with the Specimen on it, in one undo step.
- **Snapshot slots.** Six per device (`Device.slots`, the `specimen_slot` command), stored in the
  project. A recall is one undo step.
- **Breed.** Parents: the sounding Specimen × Seed B. Per band, the child takes one parent or
  their mean, jittered by Atonality; locked genes are kept. It is deterministic, one undo step,
  and puts a new partner in Seed B.
- **`.specimen.json`** (`src/io/specimen_file.zig`). Holds the params by name plus the slots. An
  import is one undo step. The browser prototype's patch files import too: seed, Atonality,
  Grow All, branch mode, shared genes and locks, and two stars; the rest is counted as dropped.
- **REC / Render.** REC arms the Specimen's track and records with the transport; Render opens
  the normal render dialog.
- **Where.** In the Alien Studio, ⌘⌥Y swaps the synth area between Organism and Specimen Lab.
  It is also choosable in any area. The generic device panel keeps the 24 classic params.
  D149: in 3MAGIC, the toolbar's **Lab** chip opens it in the grid area for the selected
  Specimen (⌘⌥Y swaps back). It is the same editor, so state, undo and History names are shared.
  If the selected device is not a Specimen, a one-line hint appears next to the chip instead.
  `magic_ui.openLab(v, area)` is the entry point the D142 station panels can call.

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
