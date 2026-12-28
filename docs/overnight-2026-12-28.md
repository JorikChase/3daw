# Overnight work, 2026-12-28

Three threads, at most, run at once. Each has its own worktree and branch. The integrator merges a
branch only after its report checks out and the capped suite passes on the merged main.

**When a choice is unclear:** build the recommended option and carry on. If an alternative is
worth seeing, keep it on its own branch named `<topic>-alt-<name>` with screenshots. Write each
judgment call in the thread's report under "Choices I made" (what, why, how to switch).
Never write judgment calls as D-lines.

| Thread | Area | Order of work |
|---|---|---|
| T1 Timeline tools (D192) | `src/core`, `src/engine`, `shaper_ui`, `automation_ui`, new timeline row files | blocks → rows → audio after the tools → rows for EQ, compressor, plug-ins → handle on selected audio |
| T2 Interface (D191, D193, D196) | `layout_look_ui`, themes, params and number controls, workspaces | value reset/copy → any look per panel → palettes → workflow presets → UX click-through and design guide |
| T3 Synth station (D194, D195) | new synth engine bridge, instrument panel files | engine comparison → embed the engine → modular panel → several UIs → HUD look → sound presets |
| Then (D197) | per item | dropouts, R30/R33/R35 build items in ranked order, given to whichever thread finishes |

Shared files (`view.zig`, `root.zig`, `project.zig`, `server.zig`): small hunks, commit often, merge
`main` before each report.

## Results

Filled in as branches land.
