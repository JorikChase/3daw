# Workflow guides (D166)

The top bar's **?** button opens a menu: **Report a problem…**, **Resume …** (when a guide was
left with Exit), one **Guide: …** entry per file here (checked once finished) and **Keyboard
shortcuts**. A guide walks the user through the real UI: each step outlines one real control,
says in one short sentence what to do, and moves on when the user does it. **Show me** does it for
them; every step has **Back**, **Skip** and **Exit**. Exit keeps the place (`<prefs>/guides.zon`),
so the guide can be resumed, also after a restart.

Code: `src/ui/guide_ui.zig`. Test: `scripts/usertest_help_guides.py` → `docs/tests/help-guides/`
(every guide by hand, skipped and with Show me). The ui test "every shipped guide parses" checks
each file.

## Adding a guide

1. Write `design/guides/<id>.zon` (below).
2. Add it to `design/guides/lib.zig` (`files`), so it is embedded in the app and the web build.
3. Walk it yourself, then run the usertest (`--only <id>`).

## Format

```zig
.{
    .format = "3daw-guide",
    .version = 1,
    .id = "default",                 // unique; guides.zon remembers it
    .title = "Make a track: beat to render",   // the card's heading
    .menu = "Make a track, beat to render",    // the ? menu label (short: ≤ 30 characters)
    .about = "One line about it.",
    .order = 1,                      // menu order
    .steps = .{
        .{
            .target = "transport.play",                // the control to outline ("" = none)
            .say = "Press Space (or Play) to hear the beat.",   // one short sentence
            .done = .{ .{ .has = .{ .id = "transport.play", .text = "\"checked\":true" } } },
            .show = .{ .{ .click = "transport.play" } },
        },
    },
}
```

### Targets

A target is a UI-tree id (as `ui_get_tree` lists them) with a few extras:

- `*` matches any run of characters: `arrangement.track.*.midi_clip.*`.
- `|Name` at the end: the node's name must start with Name (`ctx_menu.item*|Alien Studio`,
  `browser.item.*|Crushed Kit`). Menu items and browser rows have positional ids, so name them.
- `{sel}` is the selected track's id (else the first track's): `arrangement.track.{sel}.header.gain`.
- The first visible match wins.

Use ids that are stable: anything the MCP tree has had for a while. Avoid ids of panels that are
being redesigned (the Specimen Lab: only `lab` and `lab.add`).

### When a step is done (`.done`, any one is enough)

| Condition | Done when |
|---|---|
| `.{ .click = "id" }` | a press lands on a visible node matching (the user's or Show me's) |
| `.{ .key = "cmd+l" }` | that chord is pressed (`cmd`, `shift`, `alt`, `ctrl` + a key name) |
| `.{ .node = "id" }` | a visible node matches |
| `.{ .gone = "id" }` | no visible node matches (a menu or dialog closed) |
| `.{ .has = .{ .id = "id", .text = "…" } }` | a matching node's JSON contains the text |
| `.{ .grows = "id" }` | more nodes match than when the step began (a clip, a track added) |
| `.{ .changes = "id" }` | the first match's value differs from when the step began |

Prefer state (`has`, `grows`, `changes`, `node`) over `click`: then a shortcut, the palette or a
right-click menu count too. A step whose state already holds when it begins is done at once (a
"Stop" step while nothing plays).

### Show me (`.show`, in order)

`.click`, `.dclick`, `.rclick` (a point), `.key` (a chord), `.text` (typed into the focused field),
`.drag = .{ .from, .to = "", .dx = 0, .dy = 0, .mods = "alt" }`. They go through the same input
queue as the user's hand.

A point is a target's centre, or an edge of it plus an offset: `arrangement.ruler:left+3`,
`arrangement.track.*.midi_clip.*:top+5` (a clip's title bar), `:right-3`, `:bottom-2`.
`X @ Y` takes x from one target and y from another: `arrangement.ruler:left+3 @
arrangement.track.{sel}.header` is bar 1 in that track's lane (lanes have no node of their own).

## Motion

None (D36, D104): the outline and the card appear and move at once; the card's fade uses
`motion.duration.fast` (0 today) and is skipped with Reduce Motion or headless. The outline does
not pulse.
