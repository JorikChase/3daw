#!/usr/bin/env python3
"""D132 linked copies + D133 relinking user test (scripts/usertest_linked_copies.py).

Launches its own 3DAW several times on one scratch HOME (`--offscreen --no-audio
--no-plugin-scan`: the window is created but never shown or activated, nothing comes to the
front; screenshots are offscreen renders over MCP `ui_screenshot`; file dialogs on the MCP stub)
and drives it over MCP like a user:

  1. a song with three sounds, saved; Save a Copy; the original goes on. Both History panels
     show the link (a branch-off marker named after the other project); clicking it opens the
     other project.
  2. the original moves to another folder: the copy finds it again by project id (both sides
     learn the new place); the copy is edited and saved: the original is untouched.
  3. the copy is deleted: the original keeps all of its history; its link is greyed and offers
     Locate; Locate refuses another project and takes the right one.
  4. D133: the original's media folder goes to another volume (a disk image mounted with
     -nobrowse under the scratch folder), one file renamed. Reopened: offline. One Locate
     restores every file of that folder (the renamed one by hash) as ONE undoable step shown on
     the History graph; killed before saving (SIGKILL), recovered from the crash backup with the
     relink; saved and reopened clean.
  5. the project folder is moved as a whole: nothing to relink (relative paths).
  6. Save As after an unsaved import: the new project gets every media file the history uses;
     with the old folder deleted, its history still resolves the late step.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_linked_copies.py

Writes docs/tests/linked-copies/{report.md, results.json, shots/}.
"""
import base64, json, math, os, shutil, signal, struct, subprocess, sys, tempfile, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import REPO, Session, crash_reports, launch_args  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "linked-copies")
BIN = "zig-out/bin/3daw"
ARGS = ["--offscreen"]


def tone(path, seconds, freq):
    n = int(48000 * seconds)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(48000)
        w.writeframes(b"".join(struct.pack("<h", int(9000 * math.sin(i * freq * 2 * math.pi / 48000))) for i in range(n)))


class App:
    """One 3DAW process on the shared HOME."""

    def __init__(self, S, home, project=None):
        args = list(ARGS) + (["--project", project] if project else [])
        self.proc, self.m, self.folder = launch_args(BIN, home, args)
        self.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-linked-copies", "version": "0"}})
        S.m = self.m

    def call(self, tool, **a):
        return self.m.call(tool, **a)

    def quit(self):
        try:
            self.proc.send_signal(signal.SIGINT)
            self.proc.wait(timeout=30)
        except Exception:
            self.proc.kill()
        time.sleep(0.5)

    def kill(self):
        self.proc.send_signal(signal.SIGKILL)
        self.proc.wait(timeout=10)
        time.sleep(0.5)


def panel_shot(S, a, name):
    """The History panel alone (the ui node), plus the window."""
    a.call("history_panel", show=True)
    try:
        a.call("ui_click", id="history.fit")
    except Exception:
        pass
    time.sleep(0.3)
    S.n_shot += 1
    fn = f"{S.n_shot:02d}-{name}.png"
    path = os.path.join(S.out, "shots", fn)
    try:
        img = a.call("ui_screenshot", id="history")
        with open(path, "wb") as f:
            f.write(base64.b64decode(img["data"]))
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", path, "--out", path], capture_output=True)
        S.shots.append(fn)
    except Exception as e:
        S.check("shots", f"shot.{name}", False, e)
    S.shot(name + "-window")


def tree(a):
    return {n["id"]: n for n in a.call("ui_get_tree")["nodes"]}


def wait_for(pred, secs=15):
    t0 = time.time()
    while time.time() - t0 < secs:
        if pred():
            return True
        time.sleep(0.2)
    return False


def status(a):
    return a.call("status_get")["project"]


def main():
    S = Session("linked-copies", OUT)  # used for checks, shots and the report (apps launched here)
    shutil.rmtree(os.path.join(OUT, "shots"), ignore_errors=True)
    os.makedirs(os.path.join(OUT, "shots"))
    scratch = tempfile.mkdtemp(prefix="3daw-ut-linked-")
    home = os.path.join(scratch, "home")
    work = os.path.join(scratch, "work")
    os.makedirs(os.path.join(work, "src"))
    crashes0 = crash_reports()
    t_start = time.time()
    vol = os.path.join(scratch, "vol")
    dmg = os.path.join(scratch, "other-volume.dmg")
    mounted = False
    a = None
    try:
        for n, (sec, f) in {"kick": (0.5, 60), "bass": (1.0, 110), "pad": (1.5, 330)}.items():
            tone(os.path.join(work, "src", f"{n}.wav"), sec, f)
        song = os.path.join(work, "projects", "Song.3daw")
        copy = os.path.join(work, "copies", "Song copy.3daw")
        os.makedirs(os.path.dirname(song))

        # ================= 1. Save a Copy: a project of its own, linked both ways
        st = "1 save a copy"
        a = App(S, home)
        tid = a.call("track_add", name="Drums")["created"]
        media = [a.call("media_import", path=os.path.join(work, "src", f"{n}.wav"))["media"] for n in ("kick", "bass", "pad")]
        for i, mid in enumerate(media):
            a.call("clip_add", track=tid, media=mid, start=i * 3840, length=1920)
        a.call("project_set_tempo", bpm=100)
        a.call("project_save", path=song)
        a.call("project_set_tempo", bpm=110)
        g0 = a.call("history_get")
        a.call("project_save_copy", path=copy)
        g = a.call("history_get")
        links = g.get("links", [])
        S.check(st, "copy.written.whole", all(os.path.exists(os.path.join(copy, p)) for p in ("project.json", "media/0001-kick.wav", "media/0003-pad.wav", "history/nodes.log", "history/refs.bin")),
                sorted(os.listdir(copy)) if os.path.isdir(copy) else "missing")
        S.check(st, "original.lists.copy", len(links) == 1 and links[0]["kind"] == "copy" and os.path.realpath(links[0]["path"]) == os.path.realpath(copy) and not links[0]["missing"], links)
        S.check(st, "link.at.copy.point", len(links) == 1 and links[0]["node"] == g["head"], (links[0]["node"] if links else None, g["head"]))
        S.check(st, "branch.stub.too", any(b["kind"] == "copy" and b["name"] == "Song copy" for b in g["branches"]), [b["name"] for b in g["branches"]])
        orig_id, copy_id = g["project_id"], (links[0]["other_id"] if links else "")
        S.data["ids"] = {"original": orig_id, "copy": copy_id}
        a.call("project_set_tempo", bpm=130)
        a.call("project_save", path=song)
        t = tree(a)
        panel_shot(S, a, "original-history-panel")
        t = tree(a)
        S.check(st, "panel.link.marker", "history.link.0" in t and "Song copy" in t["history.link.0"].get("name", ""), {k: t[k].get("name") for k in t if k.startswith("history.link")})
        # click the link: the copy opens
        a.call("ui_click", id="history.link.0")
        wait_for(lambda: status(a).get("folder", "").endswith("Song copy.3daw"), 20)
        g = a.call("history_get")
        S.check(st, "click.opens.copy", status(a).get("folder", "").endswith("Song copy.3daw") and g.get("project_id") == copy_id, status(a).get("folder"))
        lk = g.get("links", [])
        S.check(st, "copy.knows.origin", len(lk) == 1 and lk[0]["kind"] == "origin" and lk[0]["other_id"] == orig_id and os.path.realpath(lk[0]["path"]) == os.path.realpath(song) and not lk[0]["missing"], lk)
        S.check(st, "copy.has.history.to.copy.point", g["nodes_total"] >= g0["nodes_total"] and g["current_name"] == "Song copy", (g["nodes_total"], g0["nodes_total"], g["current_name"]))
        S.check(st, "copy.tempo.at.copy.point", a.call("project_get")["tempo_bpm"] == 110, a.call("project_get")["tempo_bpm"])
        panel_shot(S, a, "copy-history-panel")
        a.call("project_undo")
        S.check(st, "copy.undo.before.copy", a.call("project_get")["tempo_bpm"] == 100, a.call("project_get")["tempo_bpm"])
        a.call("project_redo")
        # and back: the link in the copy opens the original
        a.call("history_link", link="0", op="open")
        S.check(st, "link.opens.original", status(a).get("folder", "").endswith("Song.3daw") and a.call("project_get")["tempo_bpm"] == 130, status(a).get("folder"))
        a.quit()

        # ================= 2. the original moves; the copy finds it; editing the copy leaves it alone
        st = "2 move / edit"
        song2 = os.path.join(work, "moved", "deeper", "Song.3daw")
        os.makedirs(os.path.dirname(song2))
        shutil.move(song, song2)
        a = App(S, home, copy)
        lk = a.call("history_get")["links"]
        S.check(st, "copy.found.moved.original", lk and lk[0]["path"] == os.path.realpath(song2) and not lk[0]["missing"], lk)
        a.call("project_set_tempo", bpm=99)
        a.call("project_save", path=copy)
        panel_shot(S, a, "copy-after-original-moved")
        a.quit()
        a = App(S, home, song2)
        S.check(st, "original.untouched.by.copy.edit", a.call("project_get")["tempo_bpm"] == 130, a.call("project_get")["tempo_bpm"])
        lk = a.call("history_get")["links"]
        S.check(st, "original.link.ok", lk and not lk[0]["missing"], lk)
        a.quit()

        # ================= 3. the copy is deleted: greyed link, Locate
        st = "3 delete / locate"
        far = os.path.join(scratch, "far", "a", "b", "c", "d", "e", "Song copy.3daw")
        os.makedirs(os.path.dirname(far))
        shutil.copytree(copy, far)
        shutil.rmtree(os.path.join(work, "copies"))
        a = App(S, home, song2)
        g = a.call("history_get")
        S.check(st, "original.opens.whole", status(a).get("missing_media") == 0 and a.call("project_get")["tempo_bpm"] == 130 and g["undo_steps"] >= 4, (status(a).get("missing_media"), g["undo_steps"]))
        S.check(st, "link.missing", g["links"] and g["links"][0]["missing"], g["links"])
        panel_shot(S, a, "original-copy-missing-greyed")
        t = tree(a)
        S.check(st, "panel.offers.locate", "history.link.0" in t and "Locate" in t["history.link.0"].get("name", ""), t.get("history.link.0", {}).get("name"))
        try:
            a.call("history_link", link="0", op="locate", path=song2)
            S.check(st, "locate.refuses.other.project", False, "accepted the original itself")
        except RuntimeError as e:
            S.check(st, "locate.refuses.other.project", "NotThatProject" in str(e), str(e)[:200])
        a.call("history_link", link="0", op="locate", path=far)
        g = a.call("history_get")
        S.check(st, "locate.restores.link", not g["links"][0]["missing"] and g["links"][0]["path"] == os.path.realpath(far), g["links"])
        panel_shot(S, a, "original-copy-located")
        a.call("project_save", path=song2)
        a.quit()
        # the copy's back-link learnt where the original is
        a = App(S, home, far)
        lk = a.call("history_get")["links"]
        S.check(st, "copy.back.link", lk and lk[0]["path"] == os.path.realpath(song2) and not lk[0]["missing"] and a.call("project_get")["tempo_bpm"] == 99, lk)
        a.quit()

        # ================= 4. D133: the media folder goes to another volume
        st = "4 relink"
        r = subprocess.run(["hdiutil", "create", "-size", "20m", "-fs", "HFS+", "-volname", "LinkedTest", dmg], capture_output=True, text=True)
        os.makedirs(vol)
        r2 = subprocess.run(["hdiutil", "attach", "-nobrowse", "-noverify", "-mountpoint", vol, dmg], capture_output=True, text=True)
        mounted = r2.returncode == 0
        S.check(st, "other.volume.mounted", mounted and os.stat(vol).st_dev != os.stat(song2).st_dev, (r.returncode, r2.returncode, r2.stderr[-200:]))
        dest = os.path.join(vol if mounted else os.path.join(scratch, "vol-fallback"), "Samples", "old project")
        os.makedirs(dest, exist_ok=True)
        moved = sorted(os.listdir(os.path.join(song2, "media")))
        for n in moved:
            to = "renamed bass take.wav" if "bass" in n else n
            shutil.copy2(os.path.join(song2, "media", n), os.path.join(dest, to))
            os.remove(os.path.join(song2, "media", n))
        S.data["moved_to_volume"] = sorted(os.listdir(dest))
        # the linked copy has the same media and is searched first (4b checks that): parked
        # where no search goes, so this scenario is the other volume alone
        parked = os.path.join(scratch, ".parked", "Song copy.3daw")
        os.makedirs(os.path.dirname(parked))
        shutil.move(far, parked)
        a = App(S, home, song2)
        mm = a.call("media_missing", op="list")
        wait_for(lambda: not a.call("media_missing", op="list")["searching"], 30)
        mm = a.call("media_missing", op="list")
        S.check(st, "offline.after.move", len(mm["media"]) == 3 and len(mm["offline"]) == 3, [(x["path"], x["state"]) for x in mm["media"]])
        a.call("media_missing", op="close")
        panel_shot(S, a, "relink-before")
        g0 = a.call("history_get", all=True)
        kick = next(x for x in mm["media"] if "kick" in x["path"])
        a.call("media_missing", op="locate", media=kick["media"], path=os.path.join(dest, os.path.basename(kick["path"])))
        mm = a.call("media_missing", op="list")
        S.check(st, "one.locate.finds.folder", all(x["state"] == "found" for x in mm["media"]) and not mm["offline"], [(x["path"], x["state"], x["found"]) for x in mm["media"]])
        bass = next((x for x in mm["media"] if "bass" in x["path"]), {})
        S.check(st, "renamed.found.by.hash", bass.get("found", "").endswith("renamed bass take.wav"), bass)
        S.check(st, "files.back.in.project", all(os.path.isfile(os.path.join(song2, "media", n)) for n in moved), sorted(os.listdir(os.path.join(song2, "media"))))
        g = a.call("history_get", all=True)
        new = [n for n in g["nodes"] if n["id"] >= g0["nodes_total"]]
        steps = [n for n in new if not n["silent"]]
        S.check(st, "one.step", len(steps) == 1 and steps[0]["label"] == "relink 3 media" and g["head"] == new[-1]["id"], new)
        S.check(st, "undoable", g["undo_steps"] == g0["undo_steps"] + 1, (g0["undo_steps"], g["undo_steps"]))
        panel_shot(S, a, "relink-step-on-graph")
        a.call("project_undo")
        h1 = a.call("history_get")["head"]
        a.call("project_redo")
        S.check(st, "undo.redo.moves.over.it", h1 != g["head"] and a.call("history_get")["head"] == g["head"], (h1, g["head"]))
        # killed before a save: the crash backup holds the relink
        wait_for(lambda: status(a).get("backup_current"), 20)
        a.kill()
        a = App(S, home)
        offer = status(a).get("offer") or {}
        S.check(st, "crash.offer", offer.get("name") == "Song", offer)
        a.call("recovery_answer", recover=True)
        g = a.call("history_get", all=True)
        byid = {n["id"]: n for n in g["nodes"]}
        head = byid.get(g["head"], {})
        while head.get("silent") and head.get("parent") is not None:  # changes folded in after it
            head = byid[head["parent"]]
        S.check(st, "crash.recovered.with.relink", head.get("label") == "relink 3 media" and status(a).get("missing_media") == 0, (head.get("label"), status(a).get("missing_media")))
        a.call("project_save", path=song2)
        a.quit()
        a = App(S, home, song2)
        mm = a.call("media_missing", op="list")
        g = a.call("history_get", all=True)
        S.check(st, "reopen.clean", not mm["media"] and status(a).get("missing_media") == 0, mm["media"])
        S.check(st, "reopen.step.kept", any(n["label"] == "relink 3 media" for n in g["nodes"]), "relink step in the reopened history")
        a.quit()

        # ================= 4b. a file lost again: the automatic search finds it in the linked copy
        st = "4b linked copy searched"
        shutil.move(parked, far)
        os.remove(os.path.join(song2, "media", "0003-pad.wav"))
        a = App(S, home, song2)
        wait_for(lambda: not a.call("media_missing", op="list")["searching"], 30)
        mm = a.call("media_missing", op="list")
        pad = next((x for x in mm["media"] if "pad" in x["path"]), {})
        S.check(st, "found.in.linked.copy", pad.get("state") == "found" and "Song copy.3daw" in pad.get("found", "") and not mm["offline"], pad)
        a.call("project_save", path=song2)
        a.quit()

        # ================= 5. the project folder moves as a whole
        st = "5 folder moved whole"
        song3 = os.path.join(scratch, "elsewhere entirely", "Song.3daw")
        os.makedirs(os.path.dirname(song3))
        shutil.move(song2, song3)
        a = App(S, home, song3)
        mm = a.call("media_missing", op="list")
        g = a.call("history_get")
        S.check(st, "nothing.missing", not mm["media"] and status(a).get("missing_media") == 0, mm["media"])
        S.check(st, "history.intact", g["undo_steps"] >= 5, g["undo_steps"])
        S.check(st, "copy.link.still.ok", g["links"] and not g["links"][0]["missing"], g["links"])
        panel_shot(S, a, "folder-moved-whole")
        # an import after the save, never saved: only the history uses it
        tone(os.path.join(work, "src", "late.wav"), 0.75, 880)
        late = a.call("media_import", path=os.path.join(work, "src", "late.wav"))["media"]
        tid = a.call("project_get")["tracks"][0]["id"]
        a.call("clip_add", track=tid, media=late, start=4 * 3840, length=1920)
        late_node = a.call("history_get")["head"]
        a.quit()

        # ================= 6. Save As keeps every media file the history uses
        st = "6 save as"
        a = App(S, home, song3)
        S.check(st, "late.only.in.history", all(m["id"] != late for m in a.call("project_get").get("media", [])) and os.path.isfile(os.path.join(song3, "media", f"{late:04d}-late.wav")),
                [m.get("path") for m in a.call("project_get").get("media", [])])
        song4 = os.path.join(scratch, "saved as", "Song v2.3daw")
        a.call("project_save", path=song4)
        S.check(st, "history.media.copied", os.path.isfile(os.path.join(song4, "media", f"{late:04d}-late.wav")), sorted(os.listdir(os.path.join(song4, "media"))))
        a.quit()
        shutil.rmtree(song3)  # the old file is gone: the new one stands on its own
        a = App(S, home, song4)
        mm = a.call("media_missing", op="list")
        S.check(st, "new.project.complete", not mm["media"] and status(a).get("missing_media") == 0, mm["media"])
        a.call("history_jump", node=late_node)
        pj = a.call("project_get")
        S.check(st, "late.step.resolves", any(m["id"] == late for m in pj.get("media", [])) and status(a).get("missing_media") == 0, (late_node, status(a).get("missing_media")))
        panel_shot(S, a, "save-as-late-step")
        a.quit()
        a = None
    except Exception as e:
        import traceback
        traceback.print_exc()
        S.check("harness", "script.ran_to_end", False, f"{type(e).__name__}: {e}")
    finally:
        if a is not None:
            a.quit()
        if mounted:
            subprocess.run(["hdiutil", "detach", vol, "-force"], capture_output=True)
        new = sorted(crash_reports() - crashes0)
        S.check("harness", "no.crash_report", not new, f"new DiagnosticReports: {[os.path.basename(x) for x in new]}" if new else "none")
        S.data["wall_seconds"] = round(time.time() - t_start, 1)
        try:
            S.data["app_log_tail"] = open(os.path.join(home, "app.log"), errors="replace").read()[-2500:]
        except OSError:
            pass
        shutil.rmtree(scratch, ignore_errors=True)
    return S.write_report(
        "D132 linked copies, D133 relinking",
        "Save a Copy writes a complete project of its own (project, every media file the history uses, plug-in states, its own history up to the copy point) and links the two: "
        "the copy knows its origin, the original lists its copies; both History panels draw the link and open the other project with a click. "
        "Moving, deleting or editing either never breaks the other. Relinking (D133) restores every reference of a media file, finds the rest of a moved folder "
        "from one Locate, and is one undoable step on the history graph that survives a crash, save and reopen. "
        "Runs `--offscreen` (the window is never shown or activated) because `--headless` has no renderer for the History panel shots.",
        [
            "Linked projects are searched first for missing media (4b): a copy holds the same files as its origin, so a file lost in one is usually restored from the other without asking.",
            "A media replaced on purpose (D120 Replace) keeps its older path only in earlier steps; those are not listed as missing (the store holds one sound per media id, so the older file could not play separately anyway).",
            "Undo carries media entries forward (appcore Core: media is append-only), so a jump back to a step leaves a silent 'outside change' node after the next move; the relink step stays the newest real step under it (checked by walking silent parents).",
        ],
        notes=[
            "Design: the project id and the links live in the history's refs.bin (a trailing section older builds skip, refs version unchanged); Save a Copy writes the copy's whole history from memory (persist.writeCopy: every node, hot object and segment, its own id, the copy's branch current, one origin link), never through the live history writer.",
            "Links remember the other project's id, the step on both sides and its last known absolute path. Opening a project checks each link: one that moved is searched for by id (around its last place and around this project, the recent project folder, ~/Music, ~/Desktop, ~/Documents); one that is there learns this project's current path (its refs are rewritten only when no 3DAW holds its history lock).",
            "D133: clips, take lanes, freezes and sampler zones name media by id, so one relinked entry serves all of them. History.mediaEver reads every step's ops for media entries: media only earlier steps use are loaded on open when present, listed as missing when not. Locate keeps the project path, so every step and checkpoint naming it resolves again.",
            "Unit/app tests: core meta link round trip + v2 compatibility, Tree.mediaEver (removed and replaced media); tests/app/flow.zig `app D132` (copy, edit, move both, delete both, Locate refusing another project, back-links) and `app D133` (clip + take lane + freeze + sampler zone + history-only media, one Locate restores the moved folder incl. a renamed file, one step, undo/redo, jump to the history-only step, crash recovery, save/reopen, whole folder moved).",
            "Save As (D135: continues in the new file) copies the project's media and every media file a history step uses (History.mediaEver), so the new project's undo and history resolve them after the old folder is gone (step 6).",
        ])


if __name__ == "__main__":
    sys.exit(main())
