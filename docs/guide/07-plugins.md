# Plugins

[← Guide](README.md)

The desktop app hosts your **VST3, AU and CLAP** plugins. (The web version has only the
built-in devices.)

## Finding your plugins

When 3DAW starts, it checks the plugins installed on your Mac in the background and remembers
them. Plugins it already knows are not checked again; a plugin you update or install is picked
up at the next launch. There is no "rescan" button: quit and reopen 3DAW.

During that check, a plugin that opens a window or hangs for 30 s is put on a skip list and
stays there until it is updated. A few plugin families that are known to misbehave in a check
(Melodyne, Synchro Arts, Sonic Academy, Antares) are never opened in it.

To start without the check, for example when a plugin keeps popping up a window:

```bash
~/Applications/3DAW.app/Contents/MacOS/3daw --no-plugin-scan
```

## Adding a plugin

1. Select a track (click its name).
2. Press **Shift+Space**, press **⌘3** for *Devices & Plugins* (or just type), type part of the
   plugin's name, press **Return**. You can also drag the result onto a track.

![Devices & Plugins in the command palette](shots/07-palette-devices.png)

An instrument plugin becomes the track's instrument ("*name* is now the instrument").

## The plugin's header

| Button | What it does |
|---|---|
| **Open editor** | The plugin's own window. Docked in an area, or floating when the plugin is sandboxed. |
| **Sandbox** | Runs the plugin in its own process. If it crashes, it goes silent instead of taking 3DAW down. |
| **Save as panel** | Turns the plugin's parameters into a 3DAW panel you can lay out. |

## When a plugin crashes

- Plugins run inside 3DAW by default. If 3DAW crashes while a plugin is loaded, that plugin runs
  **sandboxed** from the next launch, and the status line says so.
- A sandboxed plugin that crashes says *"crashed (sandboxed): it is silent until reloaded"*.
  Reopen the project to reload it.
- Please [send the logs](11-troubleshooting.md) when a plugin crashes. The log names it.

## A project from another Mac

If a project uses a plugin that is not installed, its device says
*"… is not installed on this Mac"*. Its settings stay in the project, so installing the plugin
and reopening the project brings it back exactly.
