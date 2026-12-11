# Packaged 3DAW.app and continual updates (D112)

D112: Jorik wants a packaged **3DAW.app** with its own microphone permission that is **updated
and released continually**, offered through a **menu, not a popup**. This page covers how the app
is built, how it updates itself, and the exact steps that need Jorik's OK before the first release
goes out.

**First release done (2026-12-11, D126):** [v0.1.555](https://github.com/JorikChase/3daw/releases/tag/v0.1.555). Steps 1, 4 and 5 below were run: the release key is `~/.3daw-release.key` (outside the repo; back it up), its public key is in `buildcfg/update_pubkey.hex`, the manifest is signed and verified. Step 2: ad-hoc signing (choice c) for now, because a self-signed certificate changes Jorik's keychain. Step 3: bundle id kept as `org.3daw.dev`. Step 6 (installing it yourself) is Jorik's.

## Build it

```bash
zig build app
```

This writes `zig-out/3DAW.app` from the same build as `zig-out/bin/3daw`:

- **Info.plist** with:
  - `CFBundleIdentifier` `org.3daw.dev`, kept from the old `scripts/package.sh` so testers keep
    their privacy grants;
  - `CFBundleShortVersionString` `0.1.<n>` and `CFBundleVersion` `<n>`, where `<n>` is
    `git rev-list --count HEAD` (it only grows on main, so newer always means larger). The
    `0.1` comes from `build.zig.zon`'s version: bump it for milestones. `-Dbuild_number=` overrides
    `<n>`;
  - `TDAWBuildId` (`<hash>-<date>`, the id the title bar shows);
  - `NSMicrophoneUsageDescription`, `LSMinimumSystemVersion`, and `CFBundleIconFile` when
    `design/icon/3DAW.icns` or `design/icon/icon-1024.png` exists. The repo has no icon yet.
- **Resources**: `design/tokens.json`, themes, workspace presets and fonts. The binary finds them
  next to itself.
- **Signature**: ad-hoc (`-`), with the hardened runtime and `buildcfg/3DAW.entitlements`:
  - `audio-input`;
  - library-validation off, unsigned executable memory and JIT, which third-party VST3/AU/CLAP
    plug-ins need.

  `-Dsign_identity="<cert name>"` signs with a real certificate instead. `-Dminos=26.0` writes a
  lower minimum macOS.

Opened as an app (`open zig-out/3DAW.app --args --no-audio --no-plugin-scan`), macOS holds
**3DAW.app itself** responsible for the microphone, not the terminal. `status_get.app.responsible`
shows which one is responsible, and the user test below measured it. Arguments after `--args` work
as on the command line, `--no-plugin-scan` included. The arguments Finder and LaunchServices may
add (`-psn_…`, `-NS… value`) are ignored.

`scripts/package.sh [ref]` builds a ReleaseFast bundle from a clean checkout of `ref` and writes:

- `dist/3DAW.app`;
- `dist/3DAW-<version>.zip`, with READ-ME.txt inside;
- `dist/update.json`, when `TDAW_RELEASE_URL` (and `TDAW_RELEASE_KEY`) are set.

## How updates work

The code is in `src/app/update.zig` (the logic, std only) and `src/app/update_ctl.zig` (the app's
side).

- **Where it looks.** The app reads
  `https://github.com/JorikChase/3daw/releases/latest/download/update.json`, GitHub's redirect to
  the latest release's asset. It needs no API token and has no rate limit, but it only works for a
  **public** repository and a release that is **not marked pre-release**. `TDAW_UPDATE_URL`
  overrides the URL; tests use a local `file://` manifest.
- **When it looks.** At start and then every 6 hours, but only for the packaged app and never in a
  test run: `--prefs`, a scratch `HOME` or `TDAW_NO_UPDATE_CHECK=1` all count as test runs. A dev
  build from `zig-out/bin` never checks unless `TDAW_UPDATE_URL` is set, and it never installs.
  Settings ▸ Updates ▸ *Check automatically* turns the timer off; the choice is saved in
  settings.zon.
- **What you see.** There is no popup. When an update is found:
  - the gear gets a small accent **dot**;
  - Settings shows **Update available: 0.1.N** with *Install 0.1.N (relaunch after)* and the first
    line of the release notes;
  - after the install it shows **Relaunch to update to 0.1.N** ▸ *Relaunch now*.

  The submenu also has *This is 3DAW …*, *Check now* and *Check automatically*.
  `status_get.app` reports the same state over MCP.
- **Installing.** The app:
  1. downloads the zip with `curl`, https only;
  2. checks its size and **sha256** against the manifest;
  3. unpacks it with `ditto` into a hidden `.3DAW-update-N` folder next to the running app;
  4. checks that the bundle's id is `org.3daw.dev` and its `CFBundleVersion` is N;
  5. runs `codesign --verify --deep --strict`;
  6. swaps the bundles with **two renames**: the running app becomes `.3DAW-old-<pid>.app` and the
     new one takes its name. If the second rename fails, the first is undone.

  The running 3DAW keeps working from its already-open files. *Relaunch now* quits and reopens the
  app with the same arguments, `HOME` and `TDAW_*` settings. The old copy is deleted at the next
  start.
- **Trust.** When the app was built with a public key in `buildcfg/update_pubkey.hex` (or
  `-Dupdate_pubkey=`), it refuses any manifest without a valid **Ed25519** signature. The signature
  covers version, build, URL, sha256, size and minimum macOS. Until that key exists, the app
  trusts GitHub over https plus the sha256 in the manifest; a compromised GitHub account could then
  ship a build. The key closes that gap, which is why step 1 below exists.
- **Privacy.** A check is one anonymous HTTPS GET to github.com every 6 hours. Nothing about the
  user or the project is sent.

### The manifest

```json
{ "schema": 1, "version": "0.1.470", "build": 470, "build_id": "abc1234-20261211",
  "url": "https://github.com/JorikChase/3daw/releases/download/v0.1.470/3DAW-0.1.470.zip",
  "sha256": "…64 hex…", "size": 41234567, "min_macos": "26.0",
  "notes": "One line shown in the menu", "sig": "…128 hex…" }
```

`zig build update-manifest -- make …` writes the manifest and `… verify …` checks one; see
`tools/update_manifest.zig`.

## Steps that need Jorik's OK (first release)

Run them in this order. None of them has been done.

1. **Make the release signing key** (recommended). This keeps a stolen GitHub login from shipping
   an update.

   ```bash
   zig build update-manifest -- keygen ~/.3daw-release.key
   ```

   Keep `~/.3daw-release.key` out of the repo and back it up, for example in a password manager.
   Losing it means users must reinstall by hand once. Put the printed public key in
   `buildcfg/update_pubkey.hex` and commit it: every build after that only accepts signed
   manifests.
2. **Decide the signing identity.** This decides whether the microphone grant survives updates.
   macOS ties the grant to the code signature. An ad-hoc signature changes with every build, so
   after each update macOS will most likely **ask for the microphone again** (expected from how
   TCC stores ad-hoc grants; not tested, because nothing was granted). There are three choices:
   - **a. Self-signed certificate (free).** Keychain Access ▸ Certificate Assistant ▸ Create a
     Certificate…, name "3DAW Local", type Code Signing. Then build with
     `-Dsign_identity="3DAW Local"`. Grants survive updates built on this Mac. This changes the
     login keychain, so it is Jorik's to do.
   - **b. Apple Developer ID ($99/year) plus notarization.** No Gatekeeper warning for anyone, and
     grants survive. This is needed before strangers install it.
   - **c. Stay ad-hoc.** Click Allow after each update.
3. **Check the bundle id.** `org.3daw.dev` was kept so testers keep their grants. Changing it to,
   for example, `org.3daw.app` before the first public release is free now and costs a new prompt
   later.
4. **Build the release** (local, nothing leaves the Mac):

   ```bash
   V=0.1.$(git rev-list --count HEAD)
   TDAW_RELEASE_URL=https://github.com/JorikChase/3daw/releases/download/v$V/3DAW-$V.zip \
   TDAW_RELEASE_KEY=~/.3daw-release.key TDAW_RELEASE_NOTES="First packaged release" \
   sh scripts/package.sh
   ```

   ```bash
   zig build update-manifest -- verify --manifest dist/update.json --pubkey $(cat buildcfg/update_pubkey.hex) --zip dist/3DAW-$V.zip
   ```

5. **Publish.** This is the step that makes it public: it creates tag `v$V` and a GitHub release
   with exactly two assets. The release must not be a draft or pre-release, because
   `latest/download` skips both.

   ```bash
   gh release create v$V dist/3DAW-$V.zip dist/update.json --title "3DAW $V" --notes "First packaged release"
   ```

6. **Install it yourself.** Copy `dist/3DAW.app` to `~/Applications` or `/Applications`; any folder
   you can write to works, since 3DAW replaces itself there. Open it once with right-click ▸ Open.
   The first time a track is armed, macOS asks for the microphone **for 3DAW**: choose Allow. To
   keep launching from the terminal with the app's own permission, use:

   ```bash
   open -n ~/Applications/3DAW.app --args --project ~/Music/Song.3daw
   ```

7. **Later releases**: repeat steps 4 and 5. The installed app shows the dot within 6 hours, or at
   once with Settings ▸ Updates ▸ Check now.
8. **Optional, CI.** `docs/release/release.yml.draft` builds, signs the manifest and creates the
   release on a `v*` tag. Moving it to `.github/workflows/release.yml` enables it. It needs:
   - a repository secret `RELEASE_SIGNING_KEY` holding the key from step 1;
   - a macOS 26 runner;
   - for choice 2a or 2b, the certificate as a secret as well.

## Testing

- **Unit tests**: `zig build test-update`, also part of `zig build test`. They use local fake
  releases only: real zips made with `ditto`, ad-hoc signed bundles and a test Ed25519 key. They
  cover:
  - check, install and cleanup;
  - a tampered zip, another app's bundle and an unsigned bundle;
  - a manifest signed by someone else;
  - a dev build, which never installs.
- **User test and A/B**: `python3 -I scripts/usertest_app_package.py`. The results are in
  `docs/tests/app-package/`: `report.md`, `results.json` and `shots/`.
