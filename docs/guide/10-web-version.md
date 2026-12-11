# The web version and its limits

[← Guide](README.md)

**https://3die.fr/3daw/** runs the same 3DAW in your browser: the same interface, the same audio engine
and the same file formats. It is the quickest way to try things, and good for sketching ideas.
Use the desktop app for plugins and for working with others.

![The web version with the ?demo song](shots/10-web.png)

## Which browser

| Browser | Works? |
|---|---|
| Chrome or Edge 113+ | Everything below was tested here. |
| Safari 26 | Loads and plays. No MIDI keyboards (Safari has no Web MIDI). Recording was not tested by hand yet. |
| Firefox | Not tried yet. WebGPU must be on: it is by default on recent Windows, elsewhere set `dom.webgpu.enabled`. |

If something your browser lacks is needed, the page says what and how to get it.

## The top bar

| Button | What it does |
|---|---|
| **Recent ▾** | Projects kept in this browser. They autosave 3 s after each change. |
| **Open…** | A 3DAW project (`.3daw.zip`), an Ableton `.als`, audio files or MIDI files. |
| **Open folder…** | A 3DAW project folder, or an Ableton set's folder (so its `Samples/` come too). |
| **Save** (⌘S) | Downloads `<name>.3daw.zip`. Unzip it and open the folder in the desktop app. |
| **Export WAV** (⌘⇧E) | Renders the song to a 24-bit WAV download. |
| **Export MP3** (palette) | The same mix as an MP3 download from our own encoder, 320 kbps CBR (type 128, 160, 192, 224 or 256 after the command for another bitrate). |
| **Audio off / on** | Browsers start sound only after a click. Click once; green = sound on. |
| **Monitor** | Hear the input of armed audio tracks. Use headphones. |
| **MIDI** | Connect MIDI keyboards and controllers. |
| **?** | The keyboard shortcuts for the panel under the pointer (also ⌘? / Ctrl+?). |
| **Tour** | Replays the four-step tour you saw on your first visit. |

You can also drag files onto the window: audio lands on the track and at the time where you drop it.

Add `?demo` to the address (`https://3die.fr/3daw/?demo`) for a small ready-made song.
Add `?fresh` to start empty instead of reopening the last project.

## What only the desktop app does

- **Plugins** (VST3, AU, CLAP). The web version has only the built-in devices.
- **Collaboration** (Share / Join).
- **Online sounds** in the command palette.
- **Claude control** (the built-in MCP server).
- **Choosing the audio device.** The browser uses the system's default input and output: change them
  in the system settings.

## Other things to know

- **Storage.** Projects live in this browser's storage. Clearing site data deletes them, so
  press **Save** for anything you want to keep.
- **Recording latency** is not compensated yet. Takes can land a little late.
- **Memory.** All audio stays in memory. Very large sets may not fit.
- **Browser shortcuts win** for ⌘W, ⌘T and ⌘N. ⌘R renames and ⇧⌘R opens the render dialog,
  as in Live (reload with the browser's button); F1–F8 switch tracks 1–8 on and off.
- **Undo survives a reload.** The project's history (every step, its branches and milestones) is
  kept with the project in this browser, so after a reload or a crash ⌘Z still works. **Save**
  puts the history in the zip too, and the desktop app continues it.
- **Rendering** (⇧⌘R) downloads the file; several files (individual tracks, WAV + MP3) come as one
  zip.
- **Missing files.** When a set opens without some of its samples, the missing-files dialog lists
  them: **Search Folder…** asks for a folder, **Locate…** / **Replace…** for a file.
- **Ctrl, not ⌘**, on Windows and Linux: where the guide says ⌘, press Ctrl, and Alt for ⌥.
- **Ableton sets** whose samples are FLAC or MP3 inside the set folder show those samples as missing.
