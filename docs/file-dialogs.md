# File dialogs

Every "choose a file" place in the app goes through one small API in
`src/platform/file_dialog.zig`. From the app, call `App.openFiles` / `App.saveFile`, which also
pick the backend.

```zig
const fd = @import("platform").file_dialog; // in the app: app_mod.file_dialog
// open: empty slice = cancelled
const paths = try app.openFiles(arena, .{ .kind = .audio, .title = "Import audio", .exts = &.{ "wav", "aif" }, .multi = true });
// save: null = cancelled; the answer gets `.ext` when it lacks it
const dest = (try app.saveFile(arena, .{ .kind = .export_audio, .title = "Render to", .name = "Song.wav", .ext = "wav" })) orelse return;
```

- **OpenOpts:** `kind`, `title`, `exts` (no dots), `multi`, `folders` (folders may be chosen
  too), `folders_only`, `folder` (start folder).
- **SaveOpts:** `kind`, `title`, `name` (suggested), `folder`, `ext`.
- **Kinds:** `project`, `audio`, `midi`, `interchange` (.als / .aaf), `export_audio`,
  `export_folder`, `panel`, `rack`, `other`. Each kind remembers the folder it last used (for
  the run) and opens there next time.
- **Threading:** the calls block the main (UI) thread, modal. The audio thread keeps running.

## Backends

| | |
|---|---|
| macOS | `NSOpenPanel` / `NSSavePanel` (src/ui/objc.zig, installed when the window opens). The save panel asks before overwriting. |
| Linux | zenity, else kdialog (src/platform/files.zig). The xdg-desktop-portal FileChooser over D-Bus is TODO. |
| Windows, web | TODO: `IFileOpenDialog` / `IFileSaveDialog` and `showOpenFilePicker` / `showSaveFilePicker`. Neither app shell uses dialogs yet (docs/ports/README.md). |
| Stub | Used without a window, with `TDAW_DIALOGS=stub`, and for every dialog raised while MCP work runs, so a test never puts a panel on the user's screen where a stray Return would accept it. Answers come from a queue (`file_dialog.answer`, MCP `dialog_answer {paths}`; empty = Cancel). With nothing queued the dialog counts as cancelled and never blocks. `last_ask` / `asks` record what was asked. |

## Where it is used

- **⌘K, with no path typed:** Open project, Save project as, Import audio / MIDI / Ableton set /
  AAF, Export Ableton set / AAF / MIDI, Render song to, Export mixdown (save dialogs), Export
  stems (folder). A typed path still works as before; a cancel says "no file chosen".
- **Keys:** ⌘S saves. While the project is Untitled (still in its temp
  `$TMPDIR/3daw/session-*` folder), ⌘S asks where to save it, like Save As. ⇧⌘S is Save As;
  ⌘O is Open.
- **Device panel:** "Save as panel" stores the panel as before (so it loads), then offers a save
  dialog for a copy.
- **Sampler Rack:** "Pick files…" opens several files and folders.

## Tests

- **platform:** stub answers in order, cancel, extension added, last folder per kind.
- **app flow:** ⌘K Export stems with nothing queued (cancelled, asked once, folder kind);
  Export MIDI answered by the stub (written at the answer + `.mid`, folder remembered).
- **Manual (2026-12-10):** ⇧⌘S in a launch with a scratch HOME opened the real NSSavePanel,
  modal, until the app was quit. No screenshot: this session has no screen-recording
  permission.
