# 3DAW.app package and continual updates: user test and A/B (D112)

Run 2026-12-10 10:35 by `python3 -I scripts/usertest_app_package.py --runs 5`, on build 464
(`0.1.464`, commit 57c1264), Debug build, macOS 26.6.2, Apple Silicon. **25 of 25 checks passed.**
`results.json` holds every check, the raw timings and `status_get.app` for both launches.

Every run used a scratch `HOME`, `--no-audio --no-plugin-scan` and `TDAW_DIALOGS=stub`. No input
device was opened, so macOS never showed a microphone prompt. No permission was granted, asked
for or changed, the network was never used, and no new `3daw*.ips` crash report appeared.

## What Jorik would do

1. **Build**: `zig build app` writes `zig-out/3DAW.app`.
   - Info.plist: `org.3daw.dev`, `0.1.464` / build `464` (= `git rev-list --count HEAD`), a
     microphone usage text, and the minimum macOS.
   - Ad-hoc signature with the hardened runtime: `flags 0x10002(adhoc,runtime)`.
   - Entitlements: `device.audio-input`, plus library-validation off, unsigned executable memory
     and JIT for plug-ins.
   - `codesign --verify --deep --strict` passes.
   - There is no icon yet: the repo has none, and bundle.sh picks one up from `design/icon/` when
     it appears.
   - `spctl` rejects the build, which is expected for ad-hoc. A locally built copy has no
     quarantine flag and opens normally. A downloaded zip needs right-click ▸ Open once (READ-ME).
2. **Open it**: `open -n zig-out/3DAW.app --args --no-audio --no-plugin-scan`.
   - The window comes up and MCP answers.
   - Resources come from the bundle (`…/3DAW.app/Contents/MacOS/../Resources`).
   - The log says `plugin scan skipped`, so `--no-plugin-scan` passes through `open --args`.
   - Shots: `02-bundle-launch.png`; the terminal launch is `01-terminal-launch.png`.
3. **An update appears.** This used a local fake release: build 465 was made by a second
   `zig build app -Dbuild_number=465`, zipped, and its `update.json` written and signed by
   `zig build update-manifest`; `… verify` passed.
   - With `TDAW_UPDATE_URL` pointing at that manifest, the installed build 464 (a copy in a scratch
     Apps folder) checks at start.
   - `status_get.app.update` = `available`, `update_found` = `0.1.465`.
   - **A dot appears on the gear** and `transport.settings` reports `update_badge: true`. There is
     no popup.

   ![badge](shots/03-update-badge-crop.png)
4. **Settings ▸ Update available: 0.1.465** shows:
   - *This is 3DAW 0.1.464*;
   - *Install 0.1.465 (relaunch after)*;
   - the release note's first line;
   - *Check now*;
   - *Check automatically* (on).

   ![menu](shots/04-settings-updates-menu-crop.png)
5. **Install**: the phase goes to `ready` and the scratch `Apps/3DAW.app` is now build 465.
   - The old copy waits hidden as `.3DAW-old-<pid>.app`.
   - The swapped-in bundle passes `codesign --verify`.
   - The menu now says **Relaunch to update to 0.1.465** ▸ *Relaunch now*.

   ![relaunch](shots/05-relaunch-menu-crop.png)
6. **Relaunch now**:
   - The old process quits.
   - **1.9 s** later the new one answers with build 465 and `up_to_date`, started with the same
     arguments and the same HOME.
   - The hidden old copy was deleted at its start.
   - The new instance's MCP server took another port, because the old 7690 was still in TCP
     TIME_WAIT. The server never shares a port by design; the discovery file names the new one.

   ![up to date](shots/06-up-to-date-crop.png)

## A/B: terminal launch (A) against bundle launch (B)

Both launches use the same Debug binary: A runs `zig-out/bin/3daw` directly, B runs
`open -n -g zig-out/3DAW.app --args …`. Times run from the launch to the first MCP answer and to
the window (the transport's Settings button in the UI tree). Five runs each, alternating A and B.

| | A terminal | B bundle |
|---|---|---|
| median to MCP | 0.64 s | **0.61 s** |
| median to window | 0.85 s | **0.68 s** |
| first run (cold) to MCP | 1.81 s | 5.04 s |
| macOS holds responsible for the mic | the launching app: here Claude's `claude` binary, for Jorik **Terminal** | **`3DAW.app/Contents/MacOS/3daw`** |
| microphone state macOS reports | `denied`: the launching app's own setting | `not_asked`: 3DAW's own entry, empty until Jorik allows it |

How to read it:

- **Startup.** Warm, the bundle is as fast as the terminal launch; to the window it was slightly
  faster here. The *first* bundle launch after a build took 5 s: macOS checks a newly signed app
  once on first launch. Every later launch is warm. After an update the first launch pays that
  check once.
- **Microphone attribution.** This is the point of the bundle.
  - Started from a terminal, 3DAW borrows the terminal's microphone permission. In this run it was
    the Claude app's, which is `denied`, so recording would get digital silence. On Jorik's Mac it
    would be Terminal's.
  - Opened as an app, macOS asks about **3DAW itself**: `responsible` is the bundle's executable,
    and its state is `not_asked`. The first armed track will show the standard prompt with the
    Info.plist text.
  - Measured with `responsibility_get_pid_responsible_for_pid` and
    `AVCaptureDevice authorizationStatus`, which only reads the state and never asks.
  - After an update, an ad-hoc build will most likely be asked again, because the grant is tied to
    the signature. `docs/release.md` step 2 has the options. This was not tested, since nothing was
    granted.

## Unit tests

`zig build test-update`: 4 tests, all passing. They use local fake releases only: real `ditto`
zips, ad-hoc signed bundles and the RFC 8032 test key. They cover:

- the manifest: parse, signature, and refusal when any signed field changes or the signature is
  missing;
- newer, older and needs-a-newer-macOS;
- https / file URLs, version compare, the plist reader and the bundle path;
- check → install → swap → cleanup, synchronous and on the worker thread;
- refusals that leave the installed app untouched: a tampered zip, another app's bundle id, an
  unsigned bundle, a manifest signed by another key, and a dev build.

## Also checked

`scripts/package.sh` (ReleaseFast, clean worktree of HEAD) with `TDAW_RELEASE_URL` /
`TDAW_RELEASE_KEY` set to a throwaway key took 9 min 28 s and produced:

- `dist/3DAW.app` with `LSMinimumSystemVersion` 26.0; it verifies;
- `dist/3DAW-0.1.464.zip`, 18.5 MB, with READ-ME inside;
- a signed `dist/update.json`; `update-manifest verify` reports "signature valid, zip matches".

Nothing was uploaded, and the throwaway key and `dist/` were deleted.

## Files

- `results.json`: every check, the raw timings per run, and Info.plist, codesign and
  `status_get.app` for A and B. Local paths are written as `<repo>`, `<scratch>`, `~`.
- `shots/`: full-window screenshots 01–06 and `-crop` versions of the top right (gear, menu).
