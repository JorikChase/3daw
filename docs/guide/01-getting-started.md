# Getting started

[← Guide](README.md)

There are two ways to run 3DAW. The **web version** needs nothing installed. The **desktop app**
adds plugins and working together.

## In the browser (one minute)

1. Open **https://3die.fr/3daw/** in Chrome or Edge (Safari 26 works too, see
   [The web version](10-web-version.md)).
2. A short tour points at the four things you need. **Skip tour** hides it for good, and the **Tour**
   button brings it back.
3. Click **Audio off** so it turns green: browsers only play sound after a click.
4. Drag an audio file, a MIDI file or an Ableton `.als` onto the window, or open
   **https://3die.fr/3daw/?demo** for a small song to play with.

![First visit: the tour's first step](shots/01-web-tour.png)

## On your Mac

**What you need:** a Mac with Apple Silicon (M1 or newer). The ready-made app needs **macOS 26**.
On an older macOS, build it from source (below).

### Ready-made app (macOS 26)

1. Download the newest `3DAW-<build>.zip` from the GitHub releases page of `JorikChase/3daw`
   (Jorik invites your GitHub account), or use the zip Jorik sent you.
2. Unzip it and move **3DAW.app** to *Applications* (or `~/Applications`).
3. The app is not notarised by Apple yet, so the first open is blocked. Right-click **3DAW.app** →
   **Open** → **Open**. Or, in Terminal:

```bash
xattr -dr com.apple.quarantine ~/Applications/3DAW.app
```

### Let Claude Code do it

If you use the Claude desktop app, paste the prompt from
[docs/TESTER-PROMPT.md](../TESTER-PROMPT.md) into Claude Code. It installs or updates 3DAW,
shows every command before it runs it, and can zip your logs later. Pasting it again updates 3DAW.

### From source (macOS 13 or newer)

Needs Homebrew and the Command Line Tools (`xcode-select --install`).

```bash
gh repo clone JorikChase/3daw ~/3DAW
```

```bash
sh ~/3DAW/scripts/setup.sh
```

The setup script installs what is missing (zig, cmake, gh, rustup), builds 3DAW for your
macOS and opens `~/Applications/3DAW.app`. Below macOS 26 the first run also builds the
graphics library, which takes 20–60 minutes once. Run the script again to update.

## Your first minute

![3DAW with a small song](shots/01-desktop.png)

| Do this | How |
|---|---|
| Play / stop | **Space** |
| Find anything (actions, devices, tracks) | **Shift+Space**, then type ([more](03-shift-space-and-right-click.md)) |
| See the shortcuts for where your pointer is | **⌘?** |
| Bring in audio, MIDI or an Ableton set | Drag files onto the window |
| New track | **⌘T** |
| Undo / redo | **⌘Z** / **⇧⌘Z** |
| Save somewhere you choose (desktop) | **Shift+Space**, type `save as ~/Music/My Song.3daw` |

The desktop app has no menu bar yet: open, save, import and export are all commands in
**Shift+Space**. Until you save a new song somewhere, it lives in a temporary folder that macOS
clears after about a week.

Next: [Looks and layouts](02-looks-and-layouts.md).
