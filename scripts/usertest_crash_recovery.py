#!/usr/bin/env python3
"""D119 user test: unsaved work survives a crash (scripts/usertest_crash_recovery.py).

Launches its own 3DAW instances (scratch HOME, so prefs and the recovery folder are in a scratch
folder; `--no-audio --no-plugin-scan`), makes edits over MCP, kills the instance hard and
relaunches it:

  A  saved project, edits after the save, SIGKILL → the recovery dialog → Recover: project,
     media and every undo step as before; marked unsaved
  B  the recovered session edits on, SIGSEGV (the crash handler runs, then the default action)
     → Recover again; then Save clears the backup
  C  Untitled project (its folder in $TMPDIR) with an imported take, SIGKILL, and $TMPDIR's
     session folder deleted (macOS may empty it) → Recover from the backup's own media copies
  D  edits, SIGKILL → Discard: the backup is deleted, the app starts empty
  E  a clean quit leaves nothing to recover

Only instances this script started are ever signalled. Writes docs/tests/crash-recovery/.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_crash_recovery.py
"""
import glob, json, math, os, shutil, signal, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import REPO, Mcp, Session, crash_reports, launch  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "crash-recovery")
Q = 705600  # ticks per quarter (project_get.ticks_per_quarter)


def write_wav(path, freq=220.0, secs=1.0, rate=48000):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        n = int(secs * rate)
        w.writeframes(b"".join(struct.pack("<h", int(12000 * math.sin(2 * math.pi * freq * i / rate))) for i in range(n)))


def strip(v):
    """project_get without runtime-only fields."""
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k not in ("revision",)}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v


def no_media(p):
    return {k: v for k, v in p.items() if k != "media"}


def wait_for(fn, what, timeout=20.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = fn()
        if v:
            return v, time.time() - t0
        time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for {what}")


def main():
    with Session("crash-recovery", OUT) as S:
        rec_root = os.path.join(S.home, "Library", "Application Support", "3DAW", "recovery")
        media_src = os.path.join(S.scratch, "take.wav")
        write_wav(media_src)
        expected_ips = []

        def status():
            return S.call("status_get")["project"]

        def project():
            return strip(S.call("project_get"))

        def relaunch():
            S.proc, S.port, S.project_folder = launch(S.binary, S.home, S.env)
            S.m = Mcp(S.port)
            S.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-crash-recovery", "version": "0"}})

        def backed_up(step):
            (st, secs) = wait_for(lambda: (lambda s: s if s["backup_current"] else None)(status()), "backup")
            S.data.setdefault("backup_seconds", []).append(round(secs, 2))
            S.check(step, "backup.current", st["backup_written"] and st["unsaved"], f"backup of the unsaved state on disk {secs:.2f} s after the last edit ({st['backups']} written so far)")
            return st

        def crash(step, sig):
            pid = S.proc.pid
            S.proc.send_signal(sig)
            S.proc.wait(timeout=20)
            S.check(step, f"killed.{signal.Signals(sig).name}", S.proc.returncode == -sig, f"pid {pid} exit {S.proc.returncode}")
            return pid

        def edit_states(edits):
            """Run edits; returns project states before the first and after each."""
            states = [project()]
            for e in edits:
                e()
                states.append(project())
            return states

        def recover_and_verify(step, states, n_undo, answer="recover", untitled=False):
            st, secs = wait_for(lambda: (lambda s: s if s.get("offer") else None)(status()), "offer")
            offer = st["offer"]
            S.check(step, "offer.shown", offer["undo_steps"] == n_undo, f"offer for \"{offer['name']}\" saved {time.strftime('%H:%M:%S', time.localtime(offer['saved_ms'] / 1000))}, {offer['undo_steps']} undo steps (expected {n_undo})")
            tree = S.tree()
            dlg = tree.get("dialog.recovery")
            S.check(step, "dialog.recovery", dlg is not None and "dialog.recovery.recover" in tree and "dialog.recovery.discard" in tree, json.dumps(dlg.get("states") if dlg else None)[:300])
            S.shot(f"{step}-dialog")
            S.call("ui_click", id=f"dialog.recovery.{answer}")
            time.sleep(0.5)
            st = status()
            if answer == "discard":
                return st
            S.check(step, "recovered.unsaved", st["unsaved"] and st["recovered"] and st.get("offer") is None, f"unsaved {st['unsaved']}, recovered {st['recovered']}, folder {st['folder']}")
            msg = S.call("status_get").get("message") or ""
            S.check(step, "recovered.message", msg.startswith("Recovered") and "missing" not in msg, msg)
            S.shot(f"{step}-recovered")
            got = project()
            S.check(step, "project.matches", got == states[-1], f"{len(got.get('tracks', []))} tracks, {len(got.get('media', []))} media, tempo {got.get('tempo_bpm')}")
            if untitled:
                S.check(step, "untitled.folder", "/session-" in st["folder"] and os.path.isdir(os.path.join(st["folder"], "media")), st["folder"])
            # every undo step as before the crash
            # (states recorded in this run are compared one by one; older steps come from an
            # earlier recovery and are counted)
            ok = True
            checked = min(len(states) - 1, n_undo)
            for i in range(len(states) - 2, len(states) - 2 - checked, -1):
                u = S.call("project_undo")
                # media registration is not undoable (core): the media table keeps the take
                if not u.get("undone") or no_media(project()) != no_media(states[i]):
                    ok = False
                    S.check(step, f"undo.step{i}", False, f"after undo to state {i}: {json.dumps(project())[:300]}")
                    break
            older = sum(bool(S.call("project_undo").get("undone")) for _ in range(n_undo - checked)) if ok else 0
            ok = ok and older == n_undo - checked
            S.check(step, "undo.history", ok, f"{n_undo} undo steps: {checked} compared with the states before the crash, {n_undo - checked} older ones present")
            extra = S.call("project_undo")
            S.check(step, "undo.end", not extra.get("undone"), "no undo past the oldest recovered step")
            for _ in range(n_undo):
                S.call("project_redo")
            S.check(step, "redo.back", project() == states[-1], "redo returns to the recovered state")
            return st

        # ---------------- A: saved project, SIGKILL
        song = os.path.join(S.scratch, "Song.3daw")
        S.call("project_save", path=song)
        st = status()
        S.check("A", "saved.clean", not st["unsaved"] and st["backup"] and not st["backup_written"], json.dumps(st))
        tid = {}
        med = {}

        def a1():
            tid["lead"] = S.call("track_add", name="Lead")["created"]

        def a2():
            med["take"] = S.call("media_import", path=media_src)["media"]
            S.call("clip_add", track=tid["lead"], media=med["take"], start=Q, length=4 * Q, name="Take 1")

        def a3():
            S.call("track_set_gain", track=tid["lead"], db=-6.0)

        def a4():
            S.call("track_add", name="Pad")

        states = edit_states([a1, a2, a3, a4])
        backed_up("A")
        S.shot("A-before-crash")
        crash("A", signal.SIGKILL)
        S.check("A", "backup.survives", any(os.path.exists(os.path.join(d, "manifest.json")) for d in glob.glob(os.path.join(rec_root, "*"))), os.listdir(rec_root))
        relaunch()
        recover_and_verify("A", states, 4)
        S.check("A", "folder.kept", status()["folder"].rstrip("/") == song, status()["folder"])

        # ---------------- B: the recovered session edits on, SIGSEGV, recover, save
        def b1():
            S.call("track_set_gain", track=tid["lead"], db=-12.0)

        def b2():
            tid["bass"] = S.call("track_add", name="Bass")["created"]

        states_b = edit_states([b1, b2])
        backed_up("B")
        segv_pid = crash("B", signal.SIGSEGV)
        log_tail = open(os.path.join(S.home, "app.log"), errors="replace").read()
        S.check("B", "crash.handler", "3DAW crashed" in log_tail, "the crash handler ran (stderr line)")
        relaunch()
        recover_and_verify("B", states_b, 4 + 2)
        S.call("project_save", path=song)
        st, secs = wait_for(lambda: (lambda s: s if not s["unsaved"] and not s["backup_written"] else None)(status()), "save clears the backup")
        mine = os.path.join(rec_root, str(S.proc.pid))
        S.check("B", "save.clears", not st["recovered"] and os.listdir(mine) == ["lock"], f"after save: {os.listdir(mine)}")
        saved = json.load(open(os.path.join(song, "project.json")))
        S.check("B", "save.content", [t["name"] for t in saved["tracks"] if t["name"] in ("Lead", "Pad", "Bass")] == ["Lead", "Pad", "Bass"], "project.json has the recovered tracks")

        # ---------------- E (first half): a clean quit removes this session's backup folder
        pid = S.proc.pid
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)
        S.check("E", "clean.quit", not os.path.exists(os.path.join(rec_root, str(pid))), f"recovery folder after a clean quit: {os.listdir(rec_root) if os.path.isdir(rec_root) else 'none'}")

        # ---------------- C: Untitled project, SIGKILL, $TMPDIR session folder gone
        relaunch()
        st = status()
        S.check("C", "no.offer", st.get("offer") is None and "/session-" in st["folder"], f"fresh Untitled at {st['folder']}")
        untitled_folder = st["folder"]

        def c1():
            tid["vox"] = S.call("track_add", name="Vox")["created"]

        def c2():
            med["c"] = S.call("media_import", path=media_src)["media"]
            S.call("clip_add", track=tid["vox"], media=med["c"], start=0, length=2 * Q, name="Vox take")

        def c3():
            S.call("track_set_gain", track=tid["vox"], db=-3.0)

        states_c = edit_states([c1, c2, c3])
        backed_up("C")
        crash("C", signal.SIGKILL)
        session_dir = os.path.dirname(untitled_folder)
        if os.path.basename(session_dir).startswith("session-"):
            shutil.rmtree(session_dir, ignore_errors=True)  # this test's own instance only
        S.check("C", "tmpdir.wiped", not os.path.exists(untitled_folder), f"deleted {session_dir}")
        relaunch()
        recover_and_verify("C", states_c, 3, untitled=True)
        files = os.listdir(os.path.join(status()["folder"], "media"))
        S.check("C", "media.restored", len(files) == 1, f"media/ of the recovered project: {files}")

        # ---------------- D: discard
        def d1():
            S.call("track_add", name="Scratch")

        states_d = edit_states([d1])
        backed_up("D")
        crash("D", signal.SIGKILL)
        relaunch()
        st = recover_and_verify("D", states_d, 1 + 3, answer="discard")
        names = [t["name"] for t in S.call("project_get")["tracks"]]
        S.check("D", "discarded", st.get("offer") is None and not st["unsaved"] and "Scratch" not in names, f"tracks now: {names}")
        left = [d for d in glob.glob(os.path.join(rec_root, "*")) if os.path.exists(os.path.join(d, "manifest.json"))]
        S.check("D", "backup.deleted", not left, f"manifests left: {left}")
        S.shot("D-discarded")

        # ---------------- E (second half): after a clean quit there is nothing to offer
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)
        relaunch()
        st = status()
        S.check("E", "no.offer.after.clean.quit", st.get("offer") is None and "dialog.recovery" not in S.tree(), "no recovery dialog")

        # SIGSEGV leaves a macOS crash report by design (it may appear a while later): the one
        # naming our killed pid is expected, not a failure of this run
        for _ in range(60):
            for f in crash_reports() - S.crashes0:
                try:
                    if f'"pid":{segv_pid}' in open(f, errors="replace").read(4096).replace(" ", ""):
                        expected_ips.append(f)
                except OSError:
                    pass
            if expected_ips:
                break
            time.sleep(0.5)
        S.data["expected_crash_reports"] = [os.path.basename(x) for x in expected_ips]
        S.crashes0 |= set(expected_ips)

    bs = S.data.get("backup_seconds", [])
    return S.write_report(
        "D119 crash recovery",
        "Each case launches its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`), edits over MCP, kills it (SIGKILL, or SIGSEGV through the crash handler) once `status_get.project.backup_current` says the backup holds the latest edit, relaunches it, answers the recovery dialog with a click (`ui_click dialog.recovery.recover` / `.discard`) and compares `project_get` with the states recorded before the crash, step by step through undo.",
        [f"Backups were current {min(bs):.2f}–{max(bs):.2f} s after the last edit (debounce 0.3 s, at most one every 2 s, written on a worker)." if bs else "no backup timings",
         "The crash handler does not write a backup (not async-signal-safe); a crash loses at most the edits of the last ~2 s.",
         "SIGSEGV produces a macOS crash report (`3daw-*.ips`) by design; listed in results.json, not counted as a failure."],
    )


if __name__ == "__main__":
    sys.exit(main())
