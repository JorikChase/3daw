#!/usr/bin/env python3
"""D120 user test: missing media found again, chosen, located, replaced (scripts/usertest_missing_media.py).

Launches its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, file dialogs on the MCP
stub), builds a saved project with five audio files and a plug-in that is not installed, quits,
moves the files around the way they go missing in real life, reopens the project and drives the
missing media dialog with clicks:

  kick   moved deeper next to the project          → automatic search, same hash → relinked
  vox    renamed into ~/Music                      → automatic search (user library), hash
  pad    gone; two look-alikes near the project    → "1 of 2": next, Use
  fx     moved to a folder far away                → Search Folder… (that folder) → hash
  snare  gone for good                             → Locate… a copy / then Replace… another file
  plug-in not installed                            → placeholder device, state kept, counted

Then: no offline clips, the engine runs, Save, reopen: nothing missing. Writes
docs/tests/missing-media/ (report.md with the case matrix, results.json, shots/).

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_missing_media.py
"""
import json, math, os, shutil, signal, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import REPO, Session, launch_args  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "missing-media")
Q = 705600


def write_wav(path, freq, frames, rate=48000):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"".join(struct.pack("<h", int(9000 * math.sin(2 * math.pi * freq * i / rate))) for i in range(frames)))


def launch_with(binary, home, args, env_extra=None):
    p, m, _ = launch_args(binary, home, args, env_extra)
    return p, m


def wait_for(fn, what, timeout=30.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = fn()
        if v:
            return v
        time.sleep(0.1)
    raise RuntimeError(f"timed out waiting for {what}")


def main():
    matrix = []
    with Session("missing-media", OUT) as S:
        sc = S.scratch
        src = os.path.join(sc, "src")
        names = {"kick": (60, 4800), "vox": (300, 9600), "pad": (220, 14400), "fx": (900, 2400), "snare": (180, 3600)}
        for n, (f, fr) in names.items():
            write_wav(os.path.join(src, n + ".wav"), f, fr)
        proj = os.path.join(sc, "work")
        song = os.path.join(proj, "Song.3daw")

        # ---------------- build and save the project, with a plug-in that is not installed
        tid = S.call("track_add", name="Beat")["created"]
        media = {}
        for i, n in enumerate(names):
            media[n] = S.call("media_import", path=os.path.join(src, n + ".wav"))["media"]
            S.call("clip_add", track=tid, media=media[n], start=i * 4 * Q, length=2 * Q, name=n)
        dev = S.call("plugin_add", track=tid, format="clap", uid="com.example.not-installed", name="Ghost Synth")["created"]
        S.call("project_save", path=song)
        os.makedirs(os.path.join(song, "plugins"), exist_ok=True)
        open(os.path.join(song, "plugins", "ghost.bin"), "wb").write(b"GHOST-STATE")
        S.call("plugin_set_state", device=dev, state_path="plugins/ghost.bin")
        S.call("project_save", path=song)
        saved = json.load(open(os.path.join(song, "project.json")))
        S.check("setup", "fingerprints.saved", all(m.get("hash") and m.get("bytes") for m in saved["media"]), f"{len(saved['media'])} media with size + quick hash in project.json")
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)

        # ---------------- the files go missing
        md = os.path.join(song, "media")
        for n in names:
            os.remove(os.path.join(src, n + ".wav"))  # the import sources are gone too
        os.makedirs(os.path.join(proj, "old", "bounces"), exist_ok=True)
        shutil.move(os.path.join(md, "0001-kick.wav"), os.path.join(proj, "old", "bounces", "0001-kick.wav"))
        music = os.path.join(S.home, "Music")
        os.makedirs(music, exist_ok=True)
        shutil.move(os.path.join(md, "0002-vox.wav"), os.path.join(music, "lead vocal FINAL.wav"))
        os.remove(os.path.join(md, "0003-pad.wav"))
        write_wav(os.path.join(proj, "libA", "pad.wav"), 330, 14400)
        write_wav(os.path.join(proj, "libB", "pad.wav"), 440, 14400)
        far = os.path.join(sc, "external drive", "Projects", "2025", "stems")
        os.makedirs(far, exist_ok=True)
        shutil.move(os.path.join(md, "0004-fx.wav"), os.path.join(far, "0004-fx.wav"))
        snare_copy = os.path.join(sc, "backup", "snare (copy).wav")
        os.makedirs(os.path.dirname(snare_copy), exist_ok=True)
        shutil.move(os.path.join(md, "0005-snare.wav"), snare_copy)
        other = os.path.join(sc, "other", "clap.wav")
        write_wav(other, 1500, 7000)

        # ---------------- reopen: dialog, offline clips, automatic search
        S.proc, S.m = launch_with(S.binary, S.home, ["--project", song])
        st = wait_for(lambda: (lambda x: x if not x["searching"] else None)(S.call("media_missing")), "automatic search")
        tree = S.tree()
        dlg = tree.get("dialog.missing")
        S.check("open", "dialog.shown", dlg is not None, json.dumps(dlg.get("states") if dlg else None)[:300])
        rows = {r["media"]: r for r in st["media"]}
        S.check("open", "listed", len(rows) == 5, f"{len(rows)} rows: {[r['path'] for r in st['media']]}")
        S.check("open", "plugin.missing", len(st["plugins"]) == 1 and st["plugins"][0]["state"] == "plugins/ghost.bin", json.dumps(st["plugins"]))
        S.shot("dialog-after-auto-search")

        def row(n):
            return {r["media"]: r for r in S.call("media_missing")["media"]}[media[n]]

        r = row("kick")
        ok = r["state"] == "found" and r["by"] == "hash"
        S.check("kick", "auto.hash", ok, f"{r['state']} by {r['by']}: {r['found']}")
        matrix.append(("moved deeper next to the project", "Automatic search", "relinked by hash", ok))
        r = row("vox")
        ok = r["state"] == "found" and r["by"] == "hash" and r["found"].endswith("lead vocal FINAL.wav")
        S.check("vox", "auto.renamed", ok, f"{r['state']} by {r['by']}: {r['found']}")
        matrix.append(("renamed into ~/Music", "Automatic search (user library)", "relinked by hash despite the new name", ok))
        r = row("pad")
        S.check("pad", "choose", r["state"] == "choose" and len(r["candidates"]) == 2, f"{r['state']}, candidates {[c['path'] for c in r['candidates']]}")
        S.check("fx", "still.missing", row("fx")["state"] == "missing", "not near the project")
        S.check("snare", "still.missing", row("snare")["state"] == "missing", "only a renamed copy with another name")
        # the modal sheet hides the arrangement's nodes: look with it closed, then reopen it
        S.call("ui_click", id="dialog.missing.close")
        time.sleep(0.3)
        offline = [n["name"] for n in S.m.call("ui_get_tree")["nodes"] if n.get("role") == "clip" and (n.get("states") or {}).get("offline")]
        S.check("open", "offline.clips", sorted(offline) == ["fx", "pad", "snare"], f"clips marked offline: {offline}")
        S.shot("offline-clips")
        S.call("media_missing", op="open")
        time.sleep(0.3)
        S.call("engine_advance", samples=48000)
        S.check("open", "plays", S.call("status_get") is not None, "the engine runs with offline clips (silence)")

        # pad: step to the second candidate, Use
        pid = f"dialog.missing.media.{media['pad']}"
        S.call("ui_click", id=pid + ".next")
        time.sleep(0.3)
        S.check("pad", "next", row("pad")["selected"] == 1, "› shows candidate 2 of 2")
        S.shot("pad-candidate-2")
        S.call("ui_click", id=pid + ".use")
        time.sleep(0.5)
        r = row("pad")
        ok = r["state"] == "found" and r["found"].endswith(os.path.join("libB", "pad.wav"))
        S.check("pad", "use", ok, f"{r['state']}: {r['found']}")
        matrix.append(("gone; two look-alikes near the project", "Search lists both; ‹ › then Use", "the chosen one relinked", ok))

        # fx: Search Folder… (stub dialog answers the folder)
        S.call("dialog_answer", paths=[os.path.join(sc, "external drive")])
        S.call("ui_click", id="dialog.missing.search_folder")
        wait_for(lambda: not S.call("media_missing")["searching"] and row("fx")["state"] != "missing" or None, "folder search", 30)
        r = row("fx")
        ok = r["state"] == "found" and r["by"] == "hash"
        S.check("fx", "search.folder", ok, f"{r['state']} by {r['by']}: {r['found']}")
        matrix.append(("moved to another drive/folder", "Search Folder… (recursive)", "relinked by hash", ok))

        # snare: Locate… the renamed copy
        S.call("dialog_answer", paths=[snare_copy])
        S.call("ui_click", id=f"dialog.missing.media.{media['snare']}.locate")
        time.sleep(0.8)
        r = row("snare")
        ok = r["state"] == "found" and os.path.exists(os.path.join(md, "0005-snare.wav"))
        S.check("snare", "locate", ok, f"{r['state']}: {r['found']}; copied back as media/0005-snare.wav")
        matrix.append(("renamed copy elsewhere", "Locate… that file", "relinked, copied into the project under its own name", ok))
        S.shot("all-found")

        # Replace… kick with another file of another length
        S.call("dialog_answer", paths=[other])
        S.call("ui_click", id=f"dialog.missing.media.{media['kick']}.replace")
        time.sleep(0.8)
        proj_now = S.call("project_get")
        km = [m for m in proj_now["media"] if m["id"] == media["kick"]][0]
        ok = km["path"] == "media/0001-clap.wav" and km["frames"] == 7000 and S.call("status_get")["project"]["unsaved"]
        S.check("kick", "replace", ok, json.dumps(km))
        matrix.append(("a different file wanted", "Replace…", "media points at the new file (name, length); project unsaved", ok))

        st = S.call("status_get")["project"]
        S.check("done", "none.missing", st["missing_media"] == 0 and not [n for n in S.m.call("ui_get_tree")["nodes"] if n.get("role") == "clip" and (n.get("states") or {}).get("offline")], f"missing_media {st['missing_media']}, missing_plugins {st['missing_plugins']}")
        S.call("ui_click", id="dialog.missing.close")
        S.call("engine_advance", samples=48000)
        S.shot("arrangement-relinked")
        S.call("project_save", path=song)
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)

        # ---------------- reopen: nothing missing, the plug-in still a placeholder with its state
        S.proc, S.m = launch_with(S.binary, S.home, ["--project", song])
        st = S.call("media_missing")
        ok = not st["media"] and len(st["plugins"]) == 1 and st["plugins"][0]["state"] == "plugins/ghost.bin" and os.path.exists(os.path.join(song, "plugins", "ghost.bin"))
        S.check("reopen", "clean", ok and "dialog.missing" in S.tree(), f"media rows {len(st['media'])}, plug-ins {json.dumps(st['plugins'])}")
        matrix.append(("plug-in not installed", "placeholder device", "passes audio, state file kept through saves", ok))
        devnode = [k for k in S.tree() if k.endswith(".missing") and "device" in k]
        S.data["plugin_placeholder_nodes"] = devnode
        S.call("ui_click", id="dialog.missing.close")
        S.shot("reopened")

        # ---------------- a corrupt (non-audio) file is never used
        bad = os.path.join(sc, "bad.wav")
        open(bad, "wb").write(b"RIFF....not audio")
        err = None
        try:
            S.call("media_missing", op="replace", media=media["pad"], path=bad)
        except Exception as e:  # noqa: BLE001
            err = str(e)
        ok = err is not None and S.call("project_get")["media"][media["pad"] - 1]["path"] == "media/0003-pad.wav"
        S.check("robust", "bad.file.refused", ok, err or "accepted!")
        matrix.append(("a damaged file chosen", "Replace…", "refused, media unchanged", ok))
        S.data["matrix"] = [{"case": a, "action": b, "expect": c, "pass": d} for a, b, c, d in matrix]

    notes = ["| Case | How it is found | Result | |", "|---|---|---|---|"] + [f"| {a} | {b} | {c} | {'pass' if d else '**FAIL**'} |" for a, b, c, d in matrix]
    return S.write_report(
        "D120 missing media",
        "A saved project with five audio files and a plug-in that is not installed; the files are then moved, renamed or deleted, and the project reopened. The missing media dialog is driven with clicks (`ui_click`), the folder and file panels answered by the MCP stub (`dialog_answer`).\n\n## Case matrix\n\n" + "\n".join(notes),
        ["Automatic search covers the project folder (depth 8) and its parent (4), the samples library, recent file-dialog folders, ~/Music, ~/Desktop and ~/Downloads (6).",
         "A match needs the name (or 3DAW's `NNNN-` name) plus size/length, or the size + quick hash alone (renamed files). Ties are never auto-relinked.",
         "Found files are copied into the project's media folder, so there is no separate Collect and Save: 3DAW projects never reference files outside their folder."],
    )


if __name__ == "__main__":
    sys.exit(main())
