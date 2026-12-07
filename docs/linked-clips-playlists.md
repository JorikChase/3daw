# Linked clips, playlists / take lanes, clip gain envelope (D69, A54)

Code: `src/core/project.zig` ("Linked clips + playlists" block), `src/collab/schema.zig`
(`materializeLinks`), `src/io/project_file.zig` (v6), `src/engine/graph.zig` (`compileEnv`),
`src/ui/takes_ui.zig`, `src/io/als.zig` (take lanes, linked loop passes).

## Model

**Content key.** Every audio and MIDI clip has a content key: `link` if set, else its own id.
Notes (`Note.clip`), warp markers (`WarpMarker.clip`) and gain breakpoints (`GainPoint.clip`)
carry the key, not the clip id. Clips with the same key play the same content.

**Link group = a `ClipSource`** in `Project.sources` (the pool) with the key as its id. For audio
the source holds the shared scalar fields (media, `gain_db`, fades, warp settings); they are
mirrored onto every instance after every command (`normalizeLinks`), so the engine and UI keep
reading clips as before. Linking a clip for the first time uses its own id as the key, so no
note or marker is rewritten, and the key outlives the clip that gave it.

| shared by a link group | per instance |
|---|---|
| notes, warp markers, gain envelope, media, static gain, fades + shape, warp on/mode/pitch | start, length, offset (trim), name, colour, mute, view mode, playlist lane, pinned shaper lanes |

**Home track.** A key's content lives on the track of the instance with the smallest id; it moves
there after every command (and after a track removal) and collab's materialize places it by the
same rule, so the local and merged states agree.

**Playlists.** A track's clips with `lane == none` are the main playlist (the one that plays).
`Track.playlists` are the alternates; their clips carry the playlist id in `lane`. A Live take
lane and a Pro Tools alternate playlist are the same object here, shown as lanes under the track
when `Track.show_lanes` is on. A playlist has a name and a take rating (0 = unrated, 1..5).

**Gain envelope (A54).** Breakpoints at source frames of the clip's media (so they stick to the
audio through trims, tempo changes, warping and linking), in dB (−144..+36), linear in dB between
points, flat outside, added to the static `gain_db` (the offset). The engine maps the frames to
timeline samples once per compile (through the warp map when warped) and evaluates the envelope per
sample like the fades (pure function of the sample, so realtime == offline at any block size).

## Commands (each one undo step; MCP tool names in brackets)

- `duplicate_clip {clip, start, track?, linked=true}` [`clip_duplicate`]: linked instance or copy.
- `make_clip_unique {clip}` [`clip_make_unique`]: the clip gets its own copy of the content and
  leaves the group. The clip whose id is the group's key gets a new key with a source of its own
  (a group of one, no badge) so the key stays a known entity for collab validation.
- `add_playlist {track, name?, duplicate=false}` [`playlist_add`], `remove_playlist`,
  `rename_playlist`, `rate_playlist`, `swap_playlist` (the alternate becomes main, main moves into
  it), `comp_playlist {playlist, start, end}` [`playlist_comp`], `set_clip_lane {clip, lane}`,
  `set_track_lanes_shown {track, on}`.
- `add_gain_point {clip, frame, db}` [`gain_point_add`], `move_gain_point`, `remove_gain_point`,
  `clear_gain_points` [`gain_points_clear`].

**Comping** replaces the main playlist's material in [start, end) with copies of the lane's
clips cut to the range: main clips inside go, clips across an edge are trimmed, a clip across the
whole range is split (the right part is a linked instance if the clip is linked, else a copy).
Comp pieces of a linked take stay linked unless their fades had to be cut (fades are shared).
No crossfades are made (crossfade objects come later).

## Collab

New entities `source`, `playlist`, `gain_point` (Rust `KINDS`/`SUBS` lists and the order-list
validator know them). Shared audio fields are written to the source; materialize mirrors the
source onto every instance, so two users editing fades through different instances converge on one
value. Notes added concurrently through different instances all land in the shared content. A
clip whose playlist was removed concurrently plays in the main playlist. A re-formed group reuses
its key: creating a source also clears its tombstone (`del = false`).

## .als

Live 12 take lanes (`TakeLanes/TakeLanes/TakeLane`) import as playlists with their names and
clips (audio and MIDI, same conversion as arrangement clips); lanes Live showed unfolded are shown.
Live has no linked clips; what it does share is one clip's content across its loop passes, so the
passes we unroll a looped clip into are linked instances of the first pass (MIDI: the first pass
holds every note of the loop, later passes are windows on it).

## UI (minimal)

"T" in the track header (second row, right of pan) shows/hides the lanes (adding an empty one if
the track has none). Lanes sit under the automation lanes. Drag across a lane to comp that range.
Linked clips carry a "∞n" badge; clicking it makes the clip unique. ⌘K: make clip unique,
duplicate clip as linked / as copy, show take lanes, new playlist, duplicate playlist.

## Not done yet

Recording into new takes/lanes (loop recording), a clip context menu (none exists yet; the badge and
⌘K stand in), rating, renaming and swapping lanes from the UI (MCP only for now; no reordering command yet), lane solo
(audition an alternate), gain-envelope drawing on clips, crossfades at comp edges, FL pattern import
(the model is ready: patterns → linked MIDI clips), `.als` write-back of lanes and links.
