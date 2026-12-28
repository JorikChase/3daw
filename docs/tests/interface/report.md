# Interface: values, looks, palettes and workflow presets

The interface work (D193, D196, D191, D160), the whole-interface pass and the
[design guide](../../ux/design-guide.md). Real app, offscreen, no sound: `scripts/usertest_interface.py`,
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

## Step 5: the main jobs in every preset

`scripts/usertest_preset_walk.py` does the main jobs of each preset in the real app, by mouse and again
by keys, in a large (1440 × 900) and a small (1024 × 640) window. Results:

| Window | Mouse | Keys |
|---|---|---|
| 1440 × 900 | 44/44 | 34/34 |
| 1024 × 640 | 30/33 | 30/32 |

The five misses in the small window: one was a real fault (over MCP the mixer scrolled only if the
pointer was already there), now fixed; in the other four the script did not scroll to a control that
was out of view. The script is corrected, but the small-window walk has **not been run again** since.

Also looked at by eye in Classic, Studio Light and Vantage HUD.

| Found, most annoying first | Now |
|---|---|
| Clicking a track left a clip or time range selected on another track, so `S` and `C` acted on that other track | a clicked track is the only thing selected |
| After `⌘F` or a preset switch the keys stayed in the browser or another panel | `Esc` in the browser and every preset switch give them back to the timeline |
| `⇧⌘M` did nothing without a time range | one bar on the selected MIDI track, at the insert marker or the next free place; otherwise it says what is missing |
| A new track could be out of view | it is selected and scrolled to |
| After Mastering, Main stayed selected in the next preset | back to the track from before |
| The mixer did not show which strip is selected | a light line around it; the timeline scrolls to that track |
| Fader, mute, solo, pan, volume and inserts in the mixer had no name for tooltips and MCP; pan, width and volume were 8 pt targets | all named, 12 pt high, and tested |
| The Export dialog was hard to read over bright clips | the same 85 % fill as the menus |
| Small window: Production left the timeline 110 pt | the step sequencer gives way; the timeline has 277 pt |
| The large device editor kept showing a device of another track | it follows the selected track |
| The Missing plug-ins dialog said "Their clips play silence" when no audio was missing | that sentence shows only for missing audio files |
| Tooltips cut short names ("Bas…") | whole names |

## Choices I made

- `⇧⌘M` without a range makes one bar and never covers a clip.
- Dialogs are now mostly filled, like menus. Floating panels keep their Clear glass.
- In a small window Production drops the step sequencer before it squeezes the timeline.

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
- Menus stay glass (D187) but mostly filled.
- A big device editor with nothing selected shows the selected track's first device; the rack then
  shows that device as a narrow card.
- In a small window a side panel that would be squeezed below its minimum is left out.

## Tests

- Interface tests (`zig build test-ui`): 463/463, before the last merge of main.
- Preset walk: see step 5. It ran on the build before the mixer scroll fix.
- **Not run yet on this state:** the full suite, `usertest_interface.py` and `usertest_click_through.py`.
  The Mac was out of memory with several builds at once. The last full suite was after step 4: one
  failure, the Link timing test, fixed in main since.

## Not finished

- Small window (1024 × 640): Recording shows one whole track above Main. Giving the timeline more room
  pushed the mixer out at 800 × 500, so I left it.
- For the Synth Station (not changed here): in a narrow big editor the scene button B is cut off, and
  in Vantage HUD the dot on a lit device tab is hard to see.
- Organism: in a small window the line "seed: …" runs under the orb.
- In a small window longer look names are cut in the Panels part; the full name shows on pointing.
- The web build was not opened in a browser.
