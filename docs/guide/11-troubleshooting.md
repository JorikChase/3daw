# Troubleshooting

[← Guide](README.md)

## Something went wrong: send the logs

3DAW writes one log file per launch. Audio, the contents of your files and collaboration
secrets are never written to it.

1. Press **Shift+Space**, type `logs`, pick **Reveal logs in Finder**. Finder opens with the newest
   log selected. The folder is `~/Library/Logs/3DAW` (the last 20 launches are kept).
2. Zip that folder (right-click it in Finder → *Compress*) and send the zip to Jorik.
3. Write two lines with it: what you did just before, and what you expected.

If you installed 3DAW with Claude Code, you can also ask it: *"zip my 3DAW logs to the Desktop"*.
The tester prompt tells it how (and not to upload anything).

There is no "send feedback" button in the app yet: the zip and a message are the way.

## It crashed

- The log ends with the crash. Relaunch and send the zip as above.
- If a plugin was running when it crashed, 3DAW runs that plugin **sandboxed** next time and
  says so on the status line. A sandboxed plugin that crashes goes silent instead of taking
  3DAW down ([Plugins](07-plugins.md)).

## It is slow to start, or a plugin opens a window at launch

At launch 3DAW checks the plugins installed on your Mac. Plugins it already knows are skipped.
To start without that check (useful when a plugin misbehaves), launch it from Terminal:

```bash
~/Applications/3DAW.app/Contents/MacOS/3daw --no-plugin-scan
```

Plugins that open a dialog or hang during the check are remembered and skipped from then on.

## No sound

- **Desktop:** 3DAW uses the macOS default output. Pick it in *System Settings → Sound*.
  Then relaunch 3DAW.
- **Web:** press **Audio off** in the top bar, so it turns green. Browsers start sound only
  after a click. See [The web version](10-web-version.md).

## Where did my song go?

A new song that you never saved lives in a temporary folder, and macOS clears it after about
a week. Save it somewhere you choose: **Shift+Space**, then type
`save as ~/Music/My Song.3daw` and pick **Save project as** ([Opening and exporting](08-als-and-aaf.md)).
The web version autosaves into the browser; **Recent** lists those projects.

## The window looks wrong

- Take a screenshot (⇧⌘4, then Space, then click the window) and send it with the logs.
- Right-click an empty part of the panel → **Customize ▸ Look** → **Classic** puts the default
  look back. **Area menu ▸ Reset workspace to its preset** puts the layout back
  ([Looks and layouts](02-looks-and-layouts.md)).

## Which build am I on?

The window title shows the build (`<commit>-<date>`). In Terminal:

```bash
defaults read ~/Applications/3DAW.app/Contents/Info.plist CFBundleVersion
```

Put it in your message.
