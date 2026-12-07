# 3DAW tester prompt (paste into Claude Code)

Paste everything between the lines into Claude Code (`claude` in Terminal) on the tester's Mac.
Running it again later updates to the newest build.

---

Install or update the 3DAW test build on this Mac and launch it. 3DAW is a music app my friend is
building (open source, github.com/JorikChase/3daw). Be careful and transparent: never use sudo, do
not change system settings, and touch nothing except `~/Applications/3DAW.app`, a temporary folder,
and (only if I ask for logs) a zip on my Desktop. Show me each command before running it.

1. Check this Mac: `uname -m` must be `arm64` and `sw_vers -productVersion` must be 26.0 or newer.
   If not, stop and tell me.
2. Find the newest build, first match wins:
   a. If `gh` is installed and `gh release list -R JorikChase/3daw --limit 1` works, download that
      release's `3DAW-*.zip` with `gh release download <tag> -R JorikChase/3daw -p '3DAW-*.zip'` into a
      fresh folder from `mktemp -d`.
   b. Otherwise use the newest `~/Downloads/3DAW-*.zip`.
   c. Otherwise stop and tell me to download the zip Jorik sent into ~/Downloads.
   Tell me which build (the part after `3DAW-` in the file name) you found, and if
   `~/Applications/3DAW.app` already exists, which build is installed
   (`defaults read ~/Applications/3DAW.app/Contents/Info.plist CFBundleVersion`).
3. Unzip into a fresh `mktemp -d` folder. Confirm it contains `3DAW.app` and that
   `codesign --verify --deep ~/<tmp>/3DAW.app` passes (ad-hoc signed, not notarised, that is expected).
4. If 3DAW is running, ask me before quitting it (`osascript -e 'quit app "3DAW"'`).
5. `mkdir -p ~/Applications`, move any old `~/Applications/3DAW.app` to the Trash (not rm), then copy the
   new `3DAW.app` there. Projects and settings live elsewhere and are kept.
6. Remove the download quarantine so macOS lets it open:
   `xattr -dr com.apple.quarantine ~/Applications/3DAW.app`, then `open ~/Applications/3DAW.app`.
7. Tell me the installed build, and that running this same prompt again updates it.

If the app crashes or something looks wrong and I ask for logs: zip `~/Library/Logs/3DAW` to
`~/Desktop/3DAW-logs.zip` so I can send it to Jorik. Do not upload it anywhere yourself.

---
