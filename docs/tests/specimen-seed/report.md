# D125 seeded per-note randomness: null tests and A/B

2026-12-11. Specimen's per-note randomness, and that of every other native device that has some, now comes from a hash of **(note start tick, key, device id)**. It never comes from a running RNG or a note id. As a result, the same project renders to the same bits on every path. Tests: `src/engine/specimen_seed_tests.zig` (engine), `src/dsp/inst.zig` "D125" (the seed itself). A/B: `scripts/specimen_seed_ab.py`.

## What changed

| Where | Before | After |
|---|---|---|
| Specimen: noise seed and unison start phases (`src/dsp/inst.zig` `noteOn`) | hash(song sample, key, **note id**) | `noteSeed(device, tick, key)` |
| Sampler: random round robin (`rr` = random) | hash(song sample, key, **note id**) | `noteSeed(device, tick, key)` |
| Drum rack | round robin is the cycle counter only (no random mode) | unchanged |
| Effects (`src/dsp/*`) | no per-note randomness; every `std.Random` use is in a test | unchanged |

- **Tick.** The engine turns each note-on's song sample into ticks (`engine/fx.zig` `processInst`, with the graph's tempo). The seed reads that tick on a 1/960-quarter grid. A note's tick, read back from its start sample, lands on the same grid point at 44.1k, 48k and 96k and at any tempo (unit test). So the seed does not depend on the sample rate either.
- **Device id.** It is the per-device seed. Two Specimens with the same params and notes get their own noise and unison phases. Ids are saved with the project, so a reload sounds the same. A duplicated device gets a new id, and so its own seed.
- **The CLAP build of the instruments** (`fxplug/instplug.zig`) passes the host tempo while the host plays. With no musical time (host stopped), the song sample stands in for the tick, as before.

## Null tests (−120 dBFS required; all are bit-identical)

One project at 112 BPM, 48 kHz, 18 beats (462 857 frames):
- two Specimens (noise 0.9, unison 4, detune 35 ct, LFO on the cutoff) play the same notes: a repeated key, a 4-note chord and a triplet line;
- a Sampler plays random round robin over two zones.

Every render is compared with the offline render (`renderToBuffers`).

| Path | How | Null residual before | Null residual after |
|---|---|---|---|
| Live | engine audio cycle, as `engine_advance` runs it: `processCycle` in 512-sample blocks, 1 thread. Also 3 workers with odd blocks (128, 61, 256, 1, 512, 97, 64, 1024) | −inf | **−inf** (bit-identical) |
| Render dialog mixdown | `export.Render`, 1 thread and 3 workers | −inf | **−inf** |
| Frozen | Alien track: freeze render → `set_track_freeze` | −inf | **−inf** |
| Bounced | Alien 2 and Keys: freeze + flatten into one audio clip each* | −inf | **−inf** |
| Same notes, new note ids | 37 notes added and removed before each clip's notes, so every note id differs (what 3MAGIC's three input paths do) | **−5.9 dBFS** | **−inf** |

\* Bounce in place (`apply_bounce`) takes audio tracks only. For an instrument track, bounce is freeze + flatten.

Before the change, the paths already agreed with each other, because they all read the same note ids. The failure was the last row, the magic-step2 finding: rewriting the notes changed the sound.

## A/B: before vs after (musical character)

The same project, rendered by the old seeding (HEAD `29a2614`) and by the new one. Mono sums, measured by `scripts/specimen_seed_ab.py`. Audio is in `audio/` (16-bit copies of the f32 renders).

| Render | Level before / after | Peak before / after | 20 ms envelope corr. | Centroid before / after | Sample corr. |
|---|---|---|---|---|---|
| Alien (Specimen 1, solo) | −33.75 / −33.71 dB | 0.174 / 0.239 | 0.9893 | 4509 / 4489 Hz | 0.019 |
| Alien 2 (Specimen 2, solo) | −34.11 / −34.17 dB | 0.174 / 0.187 | 0.9916 | 4486 / 4512 Hz | 0.000 |
| Mix (both + Sampler) | −28.88 / −28.74 dB | 0.312 / 0.272 | 0.9908 | 3659 / 3703 Hz | 0.171 |

- The character is the same: level within 0.15 dB, envelopes correlate ≥ 0.989, spectral centroid within 1 %.
- At the sample level the noise and the unison phases are new draws, so the waveforms are different realisations (correlation ≈ 0) of the same sound.
- Peaks move with the unison start phases, which decide how the detuned voices line up at each attack.
- Existing projects therefore sound the same, but do not null against renders made before this change.

Files: `audio/before-alien.wav`, `audio/after-alien.wav`, `audio/before-alien2.wav`, `audio/after-alien2.wav`, `audio/before-mix-offline.wav`, `audio/after-mix-offline.wav`.

## Two instances differ

The two Specimens have the same params and the same notes. Soloed, they sit 0.5 dB apart in level (the second is panned), and their sample correlation is −0.02. The test requires < 0.9. The device seed keeps two instances from collapsing into one doubled voice.

## Reproduce

```
zig build test-engine -Dtest-filter=D125
zig build test-dsp -Dtest-filter=D125
TDAW_SPECIMEN_SEED_OUT=<dir> zig build test-engine "-Dtest-filter=A/B dump"   # writes the renders, prints the null tests
python3 scripts/specimen_seed_ab.py <before-dir> <after-dir> [<audio-out>]
```

The "before" folder came from the same test file run on a clean checkout of `29a2614`.

## Findings

- **Flatten failed on instrument tracks** (`src/core/render_cmd.zig`). `flatten_track` removed MIDI clips with `remove_clip`, which only knows audio clips. Flattening a frozen MIDI track (palette "Flatten track") therefore failed with `NotFound` and left the track half-done inside one command. Fixed: MIDI clips go with `remove_midi_clip`. Covered by the bounce row above.
- **The Specimen CLAP plug-in** briefly stopped nulling against the engine, because it had no device id and no host transport. D128 fixed this; see the next section.
- **Note Chance and Velocity Range** (`engine/midi.zig` `rollOf`) roll from (note id, tick). That is the sequencer, not an instrument. The id is the project note's id, which is saved, so the render paths agree. But rewriting notes with new ids re-rolls Chance, the same class of issue D125 fixed in Specimen. It is left as it is: changing it would change which notes play in existing projects, so that is Jorik's call.
- Two notes on the same key within 1/960 of a quarter share a seed (the same noise and phases). In practice that means only exact duplicates.

## D128: the Specimen CLAP plug-in, seeded like the engine

2026-12-11, branch `claude/plugin-seed`. The 3DAW instrument plug-ins (Sampler, Drum Rack, Specimen; CLAP, and VST3/AU through clap-wrapper) now seed per-note randomness exactly as the engine does: hash(note tick, key, instance seed).

- **Instance seed.** It is drawn at random when an instance is created and kept in the plug-in state (`"seed"` in the `3daw-instrument` preset, `io/inst_preset.zig`). A reloaded session therefore sounds the same, and two instances differ.
  - A state carrying a 3DAW device's id as its seed renders bit-identically to that device.
  - A plain 3DAW preset (no seed) keeps the instance's own seed.
  - The engine ignores the field: a 3DAW device always uses its device id (`FxBox.seed` is null for engine devices).
- **Tick.** It comes from the host's transport (CLAP `clap_event_transport`: tempo and song position in beats). The plug-in turns the position into the song sample and then into a tick with the same formula as the engine, so the two agree to the bit.
- **3DAW's own plug-in host now sends a transport.** The renderer passes the song position, tempo, time signature and play state to every hosted plug-in, in process and sandboxed. Before this, `transport` was null.
  - `plugins/types.zig` `Events.transport` is split per sub-block in `host.zig`, sent as a CLAP transport event (`clap.zig`), and carried in the sandbox's shared header (`sandbox.zig` / `plughost.zig`).
  - VST3/AU plug-ins hosted through the JUCE shim still get none (the shim has no play head yet).
  - Side effect: third-party CLAP plug-ins hosted in 3DAW now see tempo and position too (tempo-synced LFOs, arpeggiators), as in any DAW. Renders of such projects can change accordingly.
- **When the host gives no transport (or is stopped).** The plug-in has no musical time. It seeds from its free-running sample counter instead of the tick, as before D128.
  - The sound is the same (same seed distribution, same instance seed), but it is not the engine's bits.
  - Notes played while stopped, at the same sample count, share a position.
  - A test checks this case: against the engine the residual stays above −60 dBFS (no null), and the output is non-silent.

**Golden test restored** (`src/fxplug/tests_inst.zig`): Sampler, Drum Rack and Specimen played by the plug-in null against the 3DAW engine at −120 dBFS (bit-identical). The Specimen plug-in gets the device's id as its seed and the transport of 3DAW's renderer. The same holds sandboxed. The state holds the seed, and two fresh instances have different seeds.
