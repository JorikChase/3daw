# 3DAW tester prompt (paste into Claude Code)

Paste everything between the lines into Claude Code in the Claude desktop app (Code tab) on the tester's Mac.
Pasting it again later updates 3DAW.

---

You're Claude Code in the Claude desktop app on my Mac. Install or update 3DAW and launch it. 3DAW is
a music app my friend Jorik is building (open source, github.com/JorikChase/3daw). Be careful and transparent: never use sudo, don't change
system settings, show me each command before you run it, never type passwords or tokens for me, and
move old copies of the app to the Trash instead of deleting them. Use absolute paths (~/...), since
your working folder may be anywhere. Run anything that may take over 2 minutes as a background
command, and wait for it to finish before you go on.

First tell me this Mac's chip (`uname -m`) and macOS version (`sw_vers -productVersion`), then ask me
to choose one of two options:

**Option A: ready-made app.** Needs macOS 26 (Tahoe) or newer. If I'm on an older macOS, tell me I can
update in System Settings → General → Software Update and then come back to this option, or pick B.
1. Find the newest build, first match wins:
   - If `gh auth status` works and `gh release list -R JorikChase/3daw --limit 1` lists one, download
     its `3DAW-*.zip` with `gh release download <tag> -R JorikChase/3daw -p '3DAW-*.zip'` into a fresh
     `mktemp -d` folder.
   - Otherwise use the newest `~/Downloads/3DAW-*.zip`.
   - Otherwise stop and tell me to put the zip Jorik sent into ~/Downloads.
2. Unzip it into a fresh `mktemp -d` folder. Check it contains `3DAW.app` and that
   `codesign --verify --deep <that folder>/3DAW.app` passes. It's ad-hoc signed and not notarised,
   which is expected.
3. If 3DAW is running, ask me before you quit it (`osascript -e 'quit app "3DAW"'`).
4. Run `mkdir -p ~/Applications`, move any old `~/Applications/3DAW.app` to the Trash, then copy the new one there.
5. Run `xattr -dr com.apple.quarantine ~/Applications/3DAW.app`, then `open ~/Applications/3DAW.app`.

**Option B: build from source.** Works on macOS 13 or newer, with no macOS update needed.
1. Check Homebrew (`brew`) and the Command Line Tools (`xcode-select -p`) are installed. If either is
   missing, give me the exact install command to run in Terminal myself, and wait for me to say it's done.
2. Check `gh auth status`. If I'm not logged in, ask me to run `gh auth login` in Terminal myself
   and tell you when it's done.
3. If `~/3DAW` doesn't exist, run `gh repo clone JorikChase/3daw ~/3DAW`. If GitHub says the repo isn't
   found, tell me to ask Jorik to invite my GitHub account, and stop.
4. Run `sh ~/3DAW/scripts/setup.sh` as a background command and wait for it to finish. It installs
   zig, cmake, gh and rustup with brew if they're missing, pulls the newest code, fetches dependencies,
   builds 3DAW for this macOS version, installs `~/Applications/3DAW.app` and opens it. On a macOS older
   than 26, the first run also builds the WebGPU library (Dawn) from source, which takes 20-60 minutes
   once. Later updates take a few minutes. Give me a short progress note now and then.
5. Touch nothing outside `~/3DAW`, Homebrew packages, `~/.cargo`, `~/.rustup` and `~/Applications/3DAW.app`.

For either option: if a step fails, show me the last 40 lines of the error and stop. Don't improvise
fixes. When the app opens, tell me the installed build
(`defaults read ~/Applications/3DAW.app/Contents/Info.plist CFBundleVersion`), and that pasting this
prompt again updates it.

If the app crashes or looks wrong and I ask for logs, zip `~/Library/Logs/3DAW` to
`~/Desktop/3DAW-logs.zip` so I can send it to Jorik. Don't upload it anywhere yourself.

---
