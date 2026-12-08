# Plugin scanning: quiet by design

On 2026-12-08, Melodyne 5.4.2 opened a modal "Installation Error … (0)" dialog every time the
scanner instantiated it. A test run started with fresh prefs, which meant a fresh cache and a full
rescan, and left Jorik with a stack of dialogs. Since then the scanner
(`src/plugins/scanner.zig`, `src/plugins/meta.zig`) follows these rules.

## 1. Metadata first, instantiate last

| Format | How it is listed | Instantiated during scan? |
|---|---|---|
| VST3 with `Contents/Resources/moduleinfo.json` | the "Audio Module Class" entries of the file (JSON5 tolerated). CID = the uid JUCE reports | no |
| VST3 on the no-instantiate list (§3) | `Contents/Info.plist` only. uid `bundle:<CFBundleIdentifier>`, which the loader resolves to the bundle's first audio class when the user adds it | no |
| other VST3 (no moduleinfo.json) | probed through JUCE in a `3daw-plughost --scan` child | **yes, in the child** |
| AU | system registry: `AudioComponentFindNext` + `AudioComponentCopyName` + `AudioComponentGetVersion` (in the helper child) | no |
| CLAP | factory descriptors: the entry point is loaded, no plugin is created | no (`clap_entry.init` runs) |

Entries listed without instantiation carry `probed = false`. Their channel counts are defaults
(2 in / 2 out, 0 in for instruments) until the plugin is first loaded. Plugins are instantiated in
the app only when the user adds one.

## 2. One machine-wide cache

- **Where:** `<real home>/Library/Caches/3DAW/plugins/catalog.json`. "Real home" comes from the
  user database (`getpwuid`), **not** `$HOME`, so screenshot scripts that run
  `HOME=<scratch> 3daw` share it.
- **Test override:** `TDAW_PLUGIN_CACHE=<file>` (tests and e2e). `Scanner.scan(.{ .cache_path })`
  also takes an explicit path.
- **Key:** bundle path + mtime + size (the newest mtime and total size of `Contents/MacOS/*` and
  `Info.plist`). An unchanged bundle is never reopened, and a changed one is rescanned.
- **Format:** version 2. A version-1 file (the old `~/Library/Application Support/3DAW/plugins.json`)
  is not read, so the first scan after the update lists everything again, from metadata as above.

## 3. Dialogs, hangs and the no-instantiate list

- **Dialogs.** While a scan child works, the parent checks every 250 ms whether the child owns an
  on-screen window (`CGWindowListCopyWindowInfo`, owner pid; no screen-recording permission
  needed). A scan child never has a window of its own, so a window means a plugin opened a
  dialog. The child is killed at once, and the bundle is blocklisted **permanently**: not reopened,
  even with `retry_blocked`, until the bundle changes.
- **Hangs.** A child that goes silent until the timeout (default 30 s) is treated the same way,
  since a modal dialog off-screen looks exactly like that.
- **Crashes** still blocklist, and `retry_blocked` can try those again.
- **The built-in no-instantiate list** is `meta.no_instantiate`, matched by CFBundleIdentifier
  prefix or bundle file name:

  | Match | Why |
  |---|---|
  | `com.celemony.` / `Melodyne…` | ARA plug-in; modal installation/licence dialog outside an ARA host (seen with 5.4.2) |
  | `com.synchroarts.` / `RePitch…` | ARA (RePitch, VocAlign); licence UI on load |
  | `com.sonicacademy.` | ARA; licence UI on load |
  | `com.antares.` / `Auto-Tune…` | licence prompt on load when unlicensed |

  Add an entry when a plugin shows UI or needs a special host while being scanned.

## 4. When the app scans

At startup the app scans in the background, then reads the cached catalog.
- `--no-plugin-scan` skips the scan; `--plugin-scan` forces it.
- The scan is off by default in test runs, recognised by any of: `--prefs DIR`,
  `TDAW_NO_PLUGIN_SCAN=1`, or a `HOME` that is not the user's real home.
- In-process app tests already pass `.plugins = .{ .scan = false }`.
- The scripts under `scripts/` and the documented launch lines pass `--no-plugin-scan`.

## 5. Tests

- `src/plugins/scanner_tests.zig` uses fake bundles in `/tmp` and covers:
  - the moduleinfo.json listing and a Melodyne-like bundle, both never reaching a scan child
    (they carry the crash hook's token);
  - a hung probe killed at the timeout and blocklisted permanently, which `retry_blocked` leaves
    alone;
  - the same bundle rescanned once its size changes;
  - the cache path ignoring `HOME` and honouring `TDAW_PLUGIN_CACHE`.
- `meta.zig` tests cover the JSON5 pass, list matching, and an AU registry listing without
  instances (Apple's AUDelay).
- The full scan of the real plug-in folders stays opt-in (`TDAW_TEST_FULL_SCAN=1`). Don't run it
  on a machine where you don't want plugins probed.
