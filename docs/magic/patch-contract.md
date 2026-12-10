# Cauldron → note ball: the patch contract (D110 (1))

The cauldron synth panel is built separately. It and 3DAW exchange **one document, a patch**, written in
ZON. The panel writes it; 3DAW reads it, plays it and can write it back. Nothing else crosses the line:
no shared memory and no callbacks. The panel can live in another process, another build or the web.

3DAW's side is in `src/ui/magic/patch.zig`: `parse`, `validate`, `write`, `hash`, and a stub panel
called `brew`. The grid uses it in `src/ui/magic_ui.zig`, through `makeBall` and `syncOutput`.

## Flow

1. **Ingredients go into the cauldron.** The panel owns the ingredients, the brew map, the mortar and
   the heat sink. While the user brews, it keeps the **current patch** up to date.
2. **The panel writes the patch.** It goes in a `.zon` file, which 3DAW loads with
   `magic patch name=<path>`. An in-app panel hands over the parsed `Patch` directly.
3. **Make ball.** The current patch becomes a ball type. 3DAW creates:
   - a **source** on a channel tile, as its own MIDI track `3MAGIC Source n`, using the patch's colour
     and key;
   - an **output** on another tile, as its own track `3MAGIC Out n`, whose instrument and FX chain
     follow the patch.

   Balls from that source play the patch wherever they arrive. Over MCP:
   `magic make_ball x y x2 y2 name=<steps>`.
4. **Keep in step.** Every frame, 3DAW makes the output track match the patch:
   - It sets the instrument kind.
   - It loads the preset once per instrument device.
   - It sets the instrument params and the FX params by name, and the FX bypass.
   - It adds or adopts one FX device per patch FX, and removes FX the patch dropped.

   Edits to the patch show up on the track. Edits made on the track are overwritten while the
   output is bound to that patch.

## Document (version 1)

```zig
.{
    .format = "3daw-patch",          // required, exact
    .version = 1,                     // 1 ≤ version ≤ what 3DAW knows (else rejected)
    .name = "Ember Frost",
    .color = 0xd2a848,                // 0xRRGGBB: ball and track colour
    .key = 48,                        // default MIDI key of a source made from it
    .ingredients = .{ "ember", "frost" },        // panel data, 3DAW stores it untouched
    .brew = .{ .order_chaos = 0.2, .earth_ether = 0.6, .grind = 0, .heat = 0.5 }, // panel data
    .instrument = .{
        .kind = "specimen",           // specimen | sampler | drums (native instruments)
        .preset = "",                 // optional factory / user preset, loaded first (e.g. "Alien Kit")
        .params = .{                  // by core.fx spec name, case-insensitive, real units
            .{ .name = "Seed A", .value = 412 },
            .{ .name = "Cutoff", .value = 2400 },
        },
    },
    .fx = .{                          // chain after the instrument, in order
        .{ .kind = "saturator", .params = .{ .{ .name = "Mix", .value = 0.75 } } },
        .{ .kind = "reverb", .params = .{ .{ .name = "Space", .value = 3.6 } }, .bypass = false },
    },
}
```

- **Params are named, not indexed.** The names are the `core.fx` spec names (`src/core/fx.zig`,
  `specs(kind)`). Values are in the spec's real units and are clamped into its range. Choices take an
  index; toggles take 0 or 1. If a name is not in the spec, the document is rejected with
  `UnknownParam`. A misspelt parameter must never pass silently.
- **FX kinds:** compressor, delay, saturator, limiter, multiband, reverb, width. The EQ is not one of
  them, because filter vials own the output's EQs. Any other kind is rejected with `UnknownFx`.
- **Unknown fields are ignored**, so a newer panel can add fields without breaking an older 3DAW. When
  a field changes meaning, `version` goes up.
- **Genome:**
  - A Specimen's sound is its seeds and params: `Seed A` / `Seed B`, then Morph, Mutate, Wave, FM and
    the others.
  - A panel that designs harmonic frames directly needs a new `.genome` field, so that becomes
    `version = 2`.
  - The 16-harmonic frames are `core.genome.Genome`.
- **Samples:** sampler and drum zones come in through `preset`, which can be a factory preset or a
  user preset JSON (`docs/instruments.md`). The patch does not carry audio.

## What 3DAW guarantees

- `write(parse(x))` gives back the same patch (`hash` is equal), and the round trip is unit-tested.
- The same ingredients in the same order brew the same patch, so the stub is deterministic.
- An output bound to a patch is an ordinary track: it shows in the mixer, it can be recorded and
  rendered, and its devices can be seen in the device chain.
- The patch arena belongs to the grid. Patches that have been made into balls stay in memory while
  the map exists.

## Stub panel (until the real one lands)

`patch.brew(arena, name, ingredient_ids)` turns ingredients into a patch:
- Seven placeholder ingredients each nudge the brew and add a genome seed: ember, moss, frost,
  quartz, spore, bone, salt.
- Some ingredients also add an FX: ember adds saturator, frost reverb, spore delay, salt compressor.
- Any `bone` makes the patch a drum kit, `Alien Kit`.
- The brew position sets Morph, Mutate, FM, Noise, Cutoff and the envelope.

Over MCP: `magic cauldron name=<ingredient>` and `name=clear`. The resulting ZON is in
`state.pipeline.cauldron.patch`. Use `magic patch name=save:<path>` to write it to a file, and
`name=<path>` to load the panel's file.

## Open

- Map persistence: like the rest of the grid wiring, the patch↔output binding is view state.
- The patch could move into the project, for example as a `.zon` beside the project file, so that
  a ball type outlives the session.
- The patch is applied per output. Two patches that reach one output cannot both play: the output
  plays its own patch, and a ball's patch only decides which output `make_ball` created for it.
