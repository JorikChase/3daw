# Plug-in harvest on the M3

Your paid plug-ins are installed on the old M3 Mac, not on the M1. This kit runs there and
collects two things the M1 cannot make:

- **The harvest** (R29 §4.4): for every plug-in state in your sets, the plug-in itself reads it,
  and the kit records every parameter as the plug-in reports it: name, value, display text such as
  "-6.0 dB". 3DAW can then rebuild those devices with stand-ins at full fidelity instead of
  defaults.
- **The specs** (D180, the observer step): for each installed plug-in, how its saved state stores
  each parameter: where, in what number format, and in what units. Each finding is proven with a
  round trip. 3DAW's own readers and writers are written later, from these specs alone.

Nothing is decompiled or cracked. The kit uses only what every host uses: load the plug-in, set
and get its state, and set and read its parameters. Your sets are only read, and Live is never
opened.

## What to do

1. Plug the IORI SSD into the M3.
2. In Terminal, in the 3DAW folder, run:

   ```bash
   scripts/m3-harvest.sh
   ```

3. Leave the Mac on until it says `Done`. When it has finished, the SSD holds
   `3DAW plugin check/`. Bring it to the M1.

Optional: `scripts/m3-harvest.sh --dry-run` first. It runs the checks and prints the plan, and it
loads and writes nothing.

## What you will see

```
== Checking this Mac                 macOS, Zig 0.16, the SDK shim if the M3 is on macOS 27
== Updating 3DAW                     git pull (skipped if you have local changes), then a build
== 1/3 plugcheck                     your sets on this Mac, the installed plug-ins, the state backup
== 2/3 plugharvest                   [12/69] VST3 Pro-Q 3 (41 states)  (left: ~18 min 30 s)
== 3/3 plugspec                      [3/140] vst3 Pro-Q 3 (FabFilter)  (left: ~2 h 10 min)
== Summary                           devices per status, plug-ins that need activation
== Copying the results to the SSD
```

Every plug-in runs in its own background process. Its windows never open and it never takes
focus, so you can keep working on the Mac. A plug-in that crashes or hangs is stopped, and the run
goes on without it.

## How long it takes

| Step | Time |
|---|---|
| Build | 3–5 min the first time (if the VST3/AU host library is missing, it is built once first: +5 min, needs cmake) |
| plugcheck | 1–3 min |
| plugharvest | ~1,700 states across ~70 plug-ins: roughly 15–45 min |
| plugspec | 1–20 min per plug-in, depending on its parameter count (capped at 20 min each). The plug-ins used in your sets come first. A large collection can take a whole evening or night. |

The script is **resumable**. You can stop it any time (Ctrl-C, shut the lid) and run it again:
finished devices and finished plug-ins are skipped. The progress line shows how much is left.

## If a plug-in asks for activation

The kit never opens a licence or activation window itself. If a plug-in tries to show one, the kit
closes that process before the window appears. The plug-in is listed as **needs activation**, in
the summary and in its result files, and the run carries on.

To include it:

1. Activate it the normal way, in its own app (iLok License Manager, Native Access, Waves Central,
   iZotope Product Portal and so on) or by opening it once in Live.
2. Run `scripts/m3-harvest.sh` again. It retries only what is not finished.

Some plug-ins are never loaded:

- **Celemony / Melodyne and other ARA plug-ins.** Outside an ARA host they show an
  installation-error dialog.
- **Licence-managed ones that prompt on load (Antares Auto-Tune).** They are skipped by default.
  If Auto-Tune is activated on the M3, run:

  ```bash
  scripts/m3-harvest.sh --allow-licence-prompting
  ```

  Any window it opens is still closed unseen.
- **VST2 states.** 3DAW does not host VST2. The harvest lists them as skipped.

## Where the results go

All results go to `~/Documents/3DAW plugin check/` on the M3, and then to
`/Volumes/IORI/3DAW plugin check/`:

- `harvest/<set>/<device>.json`: one file per device, keyed like `state-backup/index.tsv`. It holds
  every parameter's `id`, `name`, normalised `value`, `display`, `units`, `default` and `steps`,
  plus the status. `harvest/index.tsv` is the overview.
- `specs/<vendor>-<plugin>-<format>.md` and `.json`. Each spec holds:
  - the containers found (for example JUCE "VC2!" XML, VST3PluginState, an AU ClassInfo plist);
  - per parameter: the location (byte offset or key), the type (float32/64, int, text, endianness),
    the units (normalised, plain, display number or step), the confidence and the blob evidence;
  - the round-trip result.

**Keep these files private.** The harvest names your songs, so the tools refuse to write inside a
git checkout. The specs hold no song names, but they stay unpublished until you decide what to
publish.

## Options

| Option | Effect |
|---|---|
| `--dry-run` | checks and plan only |
| `--no-pull` | build what is checked out |
| `--no-copy` | do not copy to the SSD |
| `--recheck` | run plugcheck again (normally it runs once per Mac) |
| `--allow-licence-prompting` | also load licence-managed plug-ins such as Auto-Tune |
| `--out <dir>`, `--ssd <dir>` | other folders |

The tools also run on their own: `zig build plugharvest -- --help` and
`zig build plugspec -- --help`. For example:

- `plugspec --only "Pro-Q"` studies one plug-in;
- `--force` redoes finished work;
- `--au aufx:dely:appl` or `--clap <file>#<id>` studies an explicit plug-in.

## Code

- `src/harvest/harvest.zig`: plugharvest. It reads `state-backup/index.tsv`, loads one sandboxed
  instance per plug-in id and reuses it across states (a new instance after a crash). It applies
  each state through `setState`, then reads `params()` and `valueToText`.
- `src/harvest/spec.zig`: plugspec. It reads the default state twice (bytes that differ are
  marked volatile), then sets each parameter to 4 values, reads the state each time, infers the
  encoding and runs the round trip. The round trip always starts from the default state, so a
  state the plug-in ignores cannot pass. A plug-in that loads states late (Surge XT) gets the state
  a second time; one that copies changes into its state late (ShaperBox 3) is read after a wait.
  A plug-in that crashes on its first silent blocks is studied without running audio (VST3 and AU
  get no song position from this host yet, and some plug-ins expect one). Any other failure is that
  plug-in's result; the run goes on.
- `src/harvest/blob.zig`: container unwrapping, text fields, encoding inference and spec-only
  write-back. It is pure and unit-tested. Besides JUCE's own wrappers and property lists it opens
  zlib streams behind a short header, VST2 `CcnK` chunks (also behind `VstW`), `sub3` XML and binary
  JUCE ValueTrees; JSON values are keyed by path. Unit "own curve" means that the location is
  known but the value follows no simple formula, only the sampled pairs.
- `src/harvest/common.zig`: installed plug-ins from metadata (plugcheck's inventory, the AU
  registry), the never-instantiate rules, the window watchdog and progress.
- In the host (`src/plugins/`):
  - sandbox ops `set_param_now` and `get_param`, plus `Instance.setParamNow` and `getParamNow`
    (main thread, no audio running);
  - `Param.units`;
  - a background-only child (`TDAW_PLUGHOST_BACKGROUND=1`: activation policy Prohibited, no
    editors).
- `scripts/m3-harvest.sh`: the runbook.

Tests on the M1 use only Apple's AUs (AUDelay, AUBandpass) and 3DAW's CLAP test plug-in:

- a harvest round trip on a synthetic backup, with ARA, VST2 and not-installed rows, and a resume;
- the spec of the test CLAP (float64 LE, plain units, offset 4);
- the spec of AUDelay (float32 BE in the ClassInfo `data` blob), with every round trip passing.
