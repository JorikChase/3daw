# 3DAW tester prompt (paste into Claude Code)

Paste everything between the lines into Claude Code (`claude` in Terminal) on the tester's Mac.
Running it again later pulls the newest code, rebuilds and relaunches.

---

Set up, update and launch 3DAW on this Mac by building it from source. 3DAW is a music app my
friend Jorik is building (open source, github.com/JorikChase/3daw). Be careful and transparent:
never use sudo, do not change system settings, show me each command before running it, and touch
nothing except `~/3DAW` (the checkout), Homebrew packages, the Rust toolchain in `~/.cargo`/`~/.rustup`,
and `~/Applications/3DAW.app` (the old copy goes to the Trash, not deleted).

1. Tell me this Mac's chip (`uname -m`) and macOS version (`sw_vers -productVersion`). It needs macOS 13
   or newer. If it's older, stop.
2. Check that Homebrew (`brew`) and the Command Line Tools (`xcode-select -p`) are installed. If either
   is missing, tell me how to install it and wait for me.
3. Check `gh auth status`. If I'm not logged in, ask me to run `gh auth login` myself (never type
   tokens or passwords for me).
4. If `~/3DAW` doesn't exist, run `gh repo clone JorikChase/3daw ~/3DAW`. If GitHub says the repo
   isn't found, tell me to ask Jorik to invite my GitHub account, and stop.
5. Run `sh ~/3DAW/scripts/setup.sh`, in the background if your tool times out. It installs zig/cmake/gh/rustup
   with brew if missing, pulls the newest code, fetches dependencies, builds 3DAW for this Mac's
   macOS, installs `~/Applications/3DAW.app` and opens it. On macOS older than 26 the first run also
   builds the WebGPU library (Dawn) from source: expect 20-60 minutes once; later updates are minutes.
6. If a step fails, show me the last 40 lines of the error and stop. Don't improvise fixes
   outside `~/3DAW`.
7. When it opens, tell me the installed build
   (`defaults read ~/Applications/3DAW.app/Contents/Info.plist CFBundleVersion`) and that pasting this
   prompt again updates it.

If the app crashes or looks wrong and I ask for logs: zip `~/Library/Logs/3DAW` to
`~/Desktop/3DAW-logs.zip` so I can send it to Jorik. Do not upload it anywhere yourself.

---
