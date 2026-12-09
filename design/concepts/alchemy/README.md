# Alchemy table laboratory — concept round (D99)

Design and discussion only; nothing is built until Jorik likes the boards (D99). Mechanics and
principles only, original procedural art, no game names or assets in the product (D6).

Boards (`python3 -I design/concepts/alchemy/src/build.py --render`):
`altar.html` (A · Cybergod Altar), `reliquary.html` (B · Pinball Reliquary), `lab.html`
(C · Alchemist Lab), `layout.html` (main-screen wireframe, 8-step flow, scaling, ZON registry,
concept mapping). PNGs in `renders/`.

## 1. Research notes (from general knowledge; no web pass this round)

**Potion-brewing loop (the reference game), as mechanics:**
1. Each ingredient is a *vector* on a 2-D map (direction + length).
2. Grinding lengthens/unlocks the vector: preparation changes how far an ingredient pushes.
3. Adding to the cauldron appends the vector to a path; *stirring* moves the vessel along it
   (you commit gradually, and can stop early).
4. Water/dilution pulls the vessel back toward the origin (undo-ish correction).
5. Salts/specials rotate or mirror the remaining path (course correction).
6. Targets (effects) sit on the map; ending inside one yields that effect, with tiers by
   accuracy. Hazard zones spoil the brew.
7. Bottling (shape, label) and a recipe book that replays a brew make results reusable.
Why it works: one readable spatial metaphor, cause → visible effect, recoverable mistakes,
and mastery = learning which ingredient pulls where.

**Pinball tables (tactile, ceremonial):** every input has light + sound + motion; lit inserts
show progress and state; modes and a score display narrate; chrome, lacquer and bulbs in a dark
room; attract mode; "tilt" as a soft fail.

**Fantasy alchemy station (open-world RPG crafting tables, principles only):** a dedicated ceremonial station you
walk up to; discovery by experiment (hidden properties revealed by use); combining shared
properties makes the result; apparatus and candlelight make it feel like a craft.

**Sci-fi altar / techno-occult / cyber-gothic:** gothic arches and reliquaries rebuilt in chrome
and circuitry; haloed machine icons; sigils as generated data marks; votive LEDs; incense as
particles; order (god) vs chaos (demon) as two poles.

## 2. Concept mapping (full table on layout.html)

- **A · Timbre alchemy — recommended.** Ingredients = sounds (samples, presets, Alien Studio
  specimens); grinding = processing amount (a real device parameter); map = timbre space on two
  audio descriptors with sound-type targets (pad, pluck, bass, lead, texture, drum, vox); stir =
  apply the chain progressively; dilute = dry/wet; salts = pitch/reverse/formant/stretch;
  hazards = clip/mud/phase; bottle = bounce + chain preset; recipe = replayable brew.
- **B · Arrangement alchemy:** loops/patterns → song energy × tension map → sections. Later, as a
  second map on the same table.
- **C · Mix alchemy:** stems → balance map → reference mixes. Overlaps mixer and goodizer (D19).

## 3. Layout and registry (layout.html)

Five D27 areas: shelves · brewing map · table (mortar, cauldron, stir, salts) · recipe book ·
sealed vessels, plus an audition strip. Scales from 1024 × 640 (shelves = icon rail, book =
overlay) to 2560 × 1440 (second map for option B). Everything modular through ZON
(`3daw.alchemy/1`): categories → shelves, ingredients (any playable source + vector or `.auto`
from fingerprints), grinders (device + param), salts (path ops), map targets/hazards; packs are
folders, hot-reloaded, MCP-visible.

## 4. Open questions for Jorik

1. Which direction leads: A Cybergod Altar, B Pinball Reliquary, C Alchemist Lab, or a blend
   (e.g. A's altar + B's tactile lights)?
2. Mapping A (timbre) first — agreed? B (arrangement) later as a second map?
3. Map axes: fixed audio descriptors (brightness × motion), or user-chosen per table?
4. Should reaching a target apply a stored chain (a "potion effect"), or only label the result?
5. Discovery: hidden ingredient properties revealed by use (game-like), or everything visible?
6. Bottling output: audio, chain preset, or both by default?
7. UI sounds and the god/demon presences: in, optional, or out?
8. Name in the UI ("Alchemy", "Altar", "Laboratory", other)?
