# Plug-in check for Ableton Live sets

After a move to a new Mac, plug-ins in finished songs can come up dead: the plug-in is missing,
installed in another format (AU instead of VST3), or installed in another major version (a separate
plug-in with its own id). `plugcheck` lists every plug-in your Live sets use, compares them with what
is installed, ranks what to reinstall, and backs up every plug-in's saved state.

It is **read-only**. Sets are opened read-only and their size and modification time are checked
after reading. Plug-ins are never loaded: only bundle metadata files are read. Nothing is downloaded.

```bash
zig build plugcheck -Doptimize=ReleaseFast
```

```bash
zig build plugcheck -Doptimize=ReleaseFast -- ~/Music/Sets --out /tmp/check --no-backup
```

| Option | Default |
|---|---|
| folders (any number) | `~/Desktop/sound`, plus `/Volumes/IORI/Desktop/sound` when mounted |
| `--out <dir>` | `~/Documents/3DAW plugin check` |
| `--plugins <dir>` (repeatable) | `/Library/Audio/Plug-Ins/{Components,VST,VST3}` and the same under `~/Library` |
| `--no-backup` | write `state-backup/` |
| `-v` | print each set as it is read |

The output names your sets and songs. Keep it private: the default output folder is outside the
repository, and nothing it writes may be committed.

## What it reads

**Sets.** Every `.als` below the folders (gzip XML). Symlinks are followed, and each file is read
once (by real path). Byte-identical copies are reported, not counted. Live's `Backup/` folders are
counted, not read. Files that are cloud placeholders (`SF_DATALESS`) are skipped, so reading them
cannot trigger a download.

For each plug-in device (`PluginDevice` with `Vst3PluginInfo` / `VstPluginInfo`, or
`AuPluginDevice`) the tool records the following. This covers tracks, returns, the main track, and
devices nested in racks and drum pads:

- track, track kind, and chain position (`3`, or `1 Audio Effect Rack "Name" › chain 2 "Wet" › 1`);
- format, name, and manufacturer. AU stores the manufacturer itself. For others it comes from
  Live's browser path `view:X-Plugins#<Vendor>:<Name>`;
- id: AU type/subtype/manufacturer codes, the VST2 `UniqueId`, or the VST3 class id
  (`Uid/Fields.0-3`, big-endian);
- whether Live had already saved it as a placeholder (`IsPlaceholderDevice`), and whether it is on;
- saved state: VST3 `ProcessorState` + `ControllerState`, AU `Buffer` (the ClassInfo plist), VST2
  `Buffer` (chunk, or only parameter values). Live's `#zip#` wrapper is inflated. Live stores no
  plug-in version, except that an AU's ClassInfo carries the component version.

**Installed plug-ins** come from metadata only:

- AU: `Contents/Info.plist` → `AudioComponents`, which gives type/subtype/manufacturer, "Vendor: Name"
  and version;
- VST3: `Contents/Resources/moduleinfo.json` (class ids, vendor, version), else `Info.plist`;
- VST2: `Info.plist` (bundle name, id, version).

The property-list reader handles XML and binary (`bplist00`) without CoreFoundation.

Plug-ins are never instantiated. The tool never runs `auval` or `pluginval` and never starts 3DAW's
own plug-in scan. Celemony/Melodyne (ARA) bundles are not opened at all.

## Classification

| Status | Meaning |
|---|---|
| OK | The same format with the same id is installed. VST2, and VST3 without `moduleinfo.json`, are matched by name, because a VST2's id is in its binary. Apple's own AUs (`appl`) count as installed. |
| wrong format | Another format of the same plug-in, same major version, is installed. |
| different major version | Another major version of it is installed. Ozone 11 vs 12 and Pro-Q 3 vs 4 have separate ids and separate state. |
| missing | No format of it is installed. |

Names are compared without the vendor and the version: "FabFilter Pro-Q 3" becomes base `proq`,
major `3`. A leading vendor word is dropped when it is the stored manufacturer, or one of a short list
of vendor names that VST2s put in their names.

**VST2 → VST3.** A VST3 built to load a VST2's sets uses a class id of `"VST"` + the VST2's
four-byte unique id + the first letters of its name. Live then loads the VST3 in the VST2's place with
the saved state. The tool flags that in two cases: when an installed VST3 has such an id for a VST2
use, and when your own sets contain VST3 uses whose id is compatible with VST2 uses of the same
plug-in. In the second case, installing the VST3 covers the VST2 uses too.

## Output

- `report.md`:
  - a summary;
  - the **reinstall list**: one row per plug-in with broken uses, ranked by the number of sets it
    fixes, the formats those uses are in, and how many sets work fully once it and all rows above
    it are installed;
  - per-plug-in counts;
  - the installed inventory;
  - a table for each set.
- `report.json`: the same data, machine-readable.
- `state-backup/`: one folder per set and per device, named `<n> <track> - <position> - <format> <name>`.
  - `device.xml`: the device element exactly as Live saved it.
  - The decoded state: `vst3-processor-state.bin`, `vst3-controller-state.bin`,
    `au-classinfo.plist`, `vst2-chunk.bin` or `vst2-parameters.f32`.
  - `descriptor.json`.
  - Also `index.tsv`, and `RESTORE.md` (the restore paths below).

  A new run replaces `state-backup/`, but only one this tool wrote, which it recognizes by
  `index.tsv`.

## Restoring a state

To read every parameter out of these states with the installed plug-ins (on the Mac that has them), see
[m3-harvest.md](m3-harvest.md) (`plugharvest`).

No restore tool exists yet. The ways back:

1. **Live, same plug-in reinstalled.** The set still holds the state, so nothing is needed.
2. **Live, the set lost it.** Work on a copy of the set: `gunzip -c`, replace the device element with
   `device.xml`, then `gzip`.
3. **3DAW.** `.als` import (D130) already restores VST3 and AU state through the JUCE shim's
   `setStateInformation`. A later tool can do the same from a backup folder: load the plug-in by its
   id, then pass it the `vst3-*.bin` pair or `au-classinfo.plist`. VST2 is not hosted. Its chunk
   needs a VST2 host, or a VST3 with a VST2-compatible id.

## Code

- `src/io/plugcheck.zig`: the pure part. Set scan, property lists, `moduleinfo.json`, identity,
  classification.
- `src/io/plugcheck_cli.zig`: folder walk, installed inventory, report, backup.
- `src/io/plugcheck_main.zig`: the command line.
- Tests use synthetic sets and bundles only. They cover a gzip'd set, a symlinked folder, a
  byte-identical copy, a `Backup/` folder, an unreadable set, an AU bundle, a VST3 with
  `moduleinfo.json`, a Melodyne bundle (not opened), and the read-only check.
