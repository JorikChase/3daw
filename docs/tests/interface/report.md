# Interface: values (D193) and any panel in any look (D196)

Steps 1 and 2 of the interface work. Real app, offscreen, no sound: `scripts/usertest_interface.py`,
**23/23 checks pass** ([list](checks.md)). Unit tests: `values_test.zig`, `panel_looks_test.zig`.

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

## Not finished

- Steps 3–6: palettes and live preview, workflow presets, the whole-interface pass, the design guide.
- Changing a panel's look is not on the undo list yet (step 3).
- 4.5:1 is checked for text on panel surfaces, not for labels on coloured clips, keys and buttons.
- Seen, not fixed: in instrument looks the compressor's "Key" button overlaps its title tab, and
  "AUTO" is cut in the monitor buttons.
- The web build has the panel-look loader but was not opened in a browser.
