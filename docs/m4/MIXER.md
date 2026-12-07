# M4 mixer: groups, returns, sends, Live built-ins (branch claude/als-mixer-devices)

Status 2026-12-07: done; `zig build test` green apart from the runner-level issues noted below.

## Model (`src/core/project.zig`, `// ---- M4 mixer`)
- `Track.role`: `normal | group | ret`. `Track.parent`: the group a track sums into (`none` = master).
  `Track.sends[12]`: `{target (a return), gain_db, pre}`; unused while `target == none`.
- Commands: `set_track_role`, `set_track_parent` (groups only, no cycles, returns stay top level),
  `set_send` (to returns only, never from a return), `remove_send`. Removing or demoting a group hands
  its children to its parent; removing or demoting a return clears the sends to it.
- MCP tools: `track_set_role`, `track_set_parent`, `send_set`, `send_remove`.
- Project file: `role`, `parent`, `sends` per track (absent = normal, top level, no sends; version stays 3).
- Collab: fields flatten like every track field; rules: `parent` and `sends#.target` are track refs,
  `sends#.gain_db` −150…24. The app sanitizer repairs merged-state cycles and bad sends.

## Engine (`graph.compileMixer`, `render.segment`)
- One bus per group/return (64 max; more act as plain tracks). Order: deepest tracks first, groups
  after their children, returns last. A bus track adds its bus to its own clips before its chain.
- Sends tap after the chain: pre = level × mute/solo; post = also × fader (before pan).
- Solo: passes up and down the group tree; returns stay audible (Live's solo-in-place).
- Groups and returns pan as a balance (unity at centre), so a centred bus adds no loss.
- PDC per edge: output latency = bus input latency + own plug-ins; every input of a bus and of the
  master is delayed to that bus's slowest input; each send has its own delay.
- Goldens (tests.zig): send −6 dB pre/post = dry + 0.501 × dry (−151 dBFS); nested groups −6/−12 dB
  (−173 dBFS) with solo/mute; plug-in in a group + dry + send→return aligned (−148 dBFS).

## .als (`src/io/als.zig`, `als_devices.zig`)
- GroupTrack/ReturnTrack → group/return tracks with mixer, plug-ins (with state) and mapped built-ins;
  `TrackGroupId` → parent; `Sends/TrackSendHolder` (index = return order, `EnabledByUser`, above the
  −70 dB floor) → sends; pre/post from `LiveSet/SendsPre/SendPreBool`.
- EQ Eight → our 8-band EQ (ParameterA; modes in the manual's order; gains × Scale; On → bypass).
  Utility → folded into track gain/pan/mute. Other built-ins listed by tag and count.
- Sweep of Jorik's 330 sets: 0 failures; groups 388/388 (1,575 tracks inside), returns 639/639,
  sends 15/38 (the other 23 are on MIDI tracks), 240 plug-ins on groups/returns, EQ Eight 92,
  Utility 9, 1,698 other built-ins skipped (Glue Compressor 491, Reverb 342, Delay 324, …).

## UI (`src/ui/mixer_ui.zig`)
- Fold toggle on group headers (view state); nesting bars; RET badge; returns stay last
  (+ Track inserts above them, "+ Return" adds one); one send bar per return (third header row,
  needs ≥ 54 px rows: on in the shipped 56 px tokens); ⌘G group the selected track, ⇧⌘G ungroup.

## Gaps
- Post-fader sends follow the fader's static value, not gain automation; sends are not automatable.
- Returns cannot send to other returns; a group's own clips are not latency-aligned with its bus input.
- EQ Eight in L/R or M/S mode imports the first channel's bands on both; its output gain is dropped.
  Utility's phase/width/mono/bass-mono are dropped (reported).
- Racks (AudioEffectGroupDevice) and Max devices are skipped whole.
- No drag-to-regroup in the UI yet (⌘G / ⇧⌘G only); sends hidden below 54 px row height.
