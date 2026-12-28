# Interface: values, looks, palettes and workflow presets

Steps 1 to 4 of the interface work (D193, D196, D191, D160). Real app, offscreen, no sound: `scripts/usertest_interface.py`,
**36/36 checks pass** ([list](checks.md)). Unit tests: `values_test.zig`, `panel_looks_test.zig`,
`layout_look_test.zig`. The sheet and the presets were also checked in a 1024 × 640 window.

## Values (D193)

Point at any value, knob, slider or fader (or reach it with Tab):

| Gesture | Result |
|---|---|
| Double-click | Back to its initial value |
| ⌘C / Ctrl+C | Copies number and unit ("-20.0 dB"); nothing is selected |
| ⌘V / Ctrl+V | Pastes a number: converts units, clamps, says so when it hit a limit |
| Return, or a digit | Types a value; Return again sets it, Esc leaves it |

Each is one undo step and shows a short note by the control
([copied](shots/06-value-compressor-copied.png), [typing](shots/01-value-volume-typing.png)).
Away from a value ⌘C and ⌘V still act on clips and notes. The behaviour lives in one module
(`values_ui.zig`); a test sweeps every value in the header, transport, clip bar, all 18 native
devices, both Clip Views, plug-in rows, mixer and Specimen panel.

## Any panel in any look (D196)

Every panel can have its own look and, separately, the colours of another look; saved with the layout.

- Set it: right-click a panel ▸ Customize ▸ Look ▸ "This panel's look…", or Layout & Look
  (⌘⌥⇧W) ▸ Panels, or MCP `ui_panel_look`. "Same as app" takes it back.
- Before: [only the Specimen panel had looks](shots/00-before-sheet-panels.png).
  After: [the sheet](shots/11-sheet-panel-picked.png).
- Mixes: [light browser, Console devices](shots/07-panels-mixed.png),
  [Alien Studio bar, Terminal arrangement](shots/08-panels-mixed-2.png),
  [four looks at once](shots/09-panels-mixed-3.png), [floating](shots/13-panel-floating.png).
- Primary, secondary and dim text is at least 4.5:1 on the panel surfaces in all 484 look + colour
  mixes (tested).

Also fixed: instrument looks (Console, Terminal, …) dropped the control row (key, scale,
quantise …) from the Live layout; it now stays in every look.

## Palettes and choosing (D191, D196)

Layout & Look (⌘⌥⇧W, or the grid button's menu):

- **Point to see, click to keep.** A look, palette or layout shows in the app while the pointer is
  on its card, or one panel shows it in the Panels part; leaving brings back what was set
  ([before](shots/14-sheet-looks.png), [pointing at Terminal](shots/15-preview-look-hover.png),
  [pointing at Mixing](shots/25-preview-layout-hover.png)). Arrow keys do the same for looks.
- **Undo.** ⌘Z / ⇧⌘Z in the sheet take back and redo layout, look, colour, glass and panel changes
  (24 steps).
- **Colours apart from the look**, for the app and for each panel
  ([Terminal in Warm Paper's colours](shots/17-look-with-other-colours.png)).
- **Your own colours** from three picks: background, main, second
  ([picking](shots/19-own-colours-picked.png), [the app in them](shots/20-own-colours-app.png)).
  The rest is derived and kept readable, even from
  [three middle greys](shots/21-own-colours-hard-case.png). Tested: text at least 4.5:1 for 168
  own palettes in all 22 looks.
- The sheet is solid now and names every look and palette
  ([before](shots/00-before-sheet-panels.png), [after](shots/22-sheet-panels-hover.png)).
- The app's look and colours are remembered between launches (they were not).
- MCP: `ui_palette`.

## Workflow presets (D160)

⌃⌥2–7, or one click in the menu or the sheet ([sheet](shots/24-sheet-layouts.png)). Details:
[docs/workspaces](../../workspaces/README.md#workflow-presets-d160).

| Preset | For |
|---|---|
| [Production](shots/26-preset-production.png) | browser, patterns, step sequencer, note editor |
| [Mixing](shots/27-preset-mixing.png) | mixer, devices and one big device editor |
| [Mastering](shots/28-preset-mastering.png) | arrives on Main, with its devices and a big editor |
| [Sound design](shots/29-preset-sound_design.png) | Organism or Specimen Lab, sample orbs |
| [Recording](shots/30-preset-recording.png) | tall tracks with inputs, mixer below |
| [Editing](shots/31-preset-editing.png) | edit modes, wide arrangement, clip, clip list |

Changes to a preset are remembered; "Reset layout" restores it, "Save as mine" keeps a copy.
The Specimen guide now uses Sound design (D177 J6): walked by hand, skipped and with Show me, 32/32.

Found and fixed on the way: the mixer panel could not scroll, so tracks past its width were out of
reach (now the wheel scrolls it and Main stays at the right); a saved copy of Arrange + Session lost
the Live headers; the clip gain line was drawn over the docked Main track; "Min:Sec" sat on "0:00".

## Step 5: the known list

| Reported | Now |
|---|---|
| Menu text mixed with what lies behind the glass | menus, the command palette, the shortcut list and tooltips keep the glass rim and a hint of the background, under an 85 % fill ([dark](shots/known-menu-classic.png), [light](shots/known-menu-studio-light.png)) |
| "Key" under the compressor's title tab | the button starts clear of the tab, at the same place in every look ([Console](shots/known-look-console.png)) |
| "AUTO" cut in the monitor switch | each part is as wide as its word needs, in small letters where capitals do not fit |
| Labels on coloured clips and buttons | one rule for all: the look's own text colour when it holds 4.5:1 on that fill, else black or white. Tested on 512 fills |
| Black text on dark accents when a look sets no text colour | same rule, also for the shared button, icons on lit transport keys, name tags and badges |
| Dividers of hidden areas over a maximised area | gone, drawn and clickable ([maximised mixer](shots/known-maximised.png)) |

Also found: in the mixer panel the volume number touched the Width bar; the rows are now apart.
The three navbar commits on `claude/default-look-de9b73` are already in `main` in a later form
(`presence_ui.openDrop`, list menu as default, the D170 radial), so there was nothing to bring over.

## Choices I made

- Double-click always resets, so it no longer opens typing. A plain click on track volume, pan or
  clip gain still types, as in Live. Return away from a value keeps "go to the start".
- An unused send: double-click adds it at 0 dB; a used one goes back to off.
- The clip gain line and note velocities count as content: double-click resets them, but ⌘C there
  copies the clip or notes. EQ nodes and automation points keep their own double-click.
- Pressing a plug-in, macro or Shaper slider no longer makes it jump to the pointer; dragging is relative.
- Dim text got lighter (or darker) in most looks to reach 4.5:1, Classic included, so Classic is a
  little less faithful to Live there.
- A floating panel with its own look is solid unless its glass is set to Clear.
- Swapping two panels' views in the sheet moves their looks along.
- Offscreen test runs never touch the system clipboard.
- The four open questions of the Layout & Look showcase are
  [answered there](../../showcase/layout-look/README.md#the-open-questions-as-chosen-d191-d196).
  In short: tabs stay, hovering previews, no extra top-bar button.
- Picking a new look returns to that look's own colours; pick colours after the look.
- The sheet's undo is separate from the project's, so ⌘Z outside the sheet never changes the layout.
- The presets keep the app's look instead of bringing one each, and keep Live's headers and gestures.
- Menus stay glass (D187) but mostly filled; dialogs and floating panels keep their Clear glass.
- A big device editor with nothing selected shows the selected track's first device; the rack then
  shows that device as a narrow card.
- In a small window a side panel that would be squeezed below its minimum is left out.

## Tests

Full suite with main merged in, run three times to the end:

| Run | Result |
|---|---|
| 1 | 1196 passed, 21 skipped, 1 failed |
| 2 | 1197 passed, 21 skipped, 0 failed |
| 3, after the last preset change | 1196 passed, 21 skipped, 1 failed |

Both failures are the same test, "link engine: alone, Play starts at once and the transport is the
session's beat" (`src/engine/link_tests.zig:95`), which compares the transport with the real Link
clock. This branch changes nothing in `src/engine` or `src/link`, and the engine tests run on their
own passed 7 times out of 7. So it looks like timing while the whole suite runs in parallel, but
that cause is not proven, and the test was not changed.

## Not finished

- Steps 5 and 6: the whole-interface pass and the design guide.
- In a small window longer look names are cut in the Panels part; the full name shows on pointing.
- The web build was not opened in a browser.
