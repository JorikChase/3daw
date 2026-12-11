#!/usr/bin/env python3
"""D119 user test: unsaved work survives a crash (scripts/usertest_crash_recovery.py).

Launches its own 3DAW instances only (scratch HOME, `--prefs <scratch>` so the backups live in
a scratch folder and the D119 test crash points are armed, `--no-audio --no-plugin-scan`),
makes edits over MCP, kills them at chosen moments and relaunches. Every recovery is answered
in the dialog with a click and checked against the states recorded before the crash, step by
step through undo. Cases (the report has the matrix):

  saved     saved project, edits, SIGKILL → recover; edits on, SIGSEGV → recover; save; reopen
  untitled  Untitled project with a recorded take, SIGKILL, $TMPDIR session folder deleted
  record    SIGKILL while recording
  save      killed while a save is writing (paused there, SIGKILL) and crashing there (SIGSEGV)
  snapshot  killed while a backup is being written (after its history records, before its refs
            and manifest): R27 recovers the newest complete step
  render    killed during a long render
  missing   a project with missing media, edits, SIGKILL → recover, then the missing dialog
  again     a crash during the recovery itself, then recovering again
  readonly  the recovery folder is read-only at launch; a backup fails mid-session and recovers
  two       two instances at once, one killed: only its work is offered
  large     64 tracks × 16 clips (1128 steps): backup timing, UI stall, recover; R27 (D124 retired):
            the backup is the history and keeps every step, in < 2 MiB
  discard   Discard deletes the backup; a clean quit leaves nothing to offer

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_crash_recovery.py

Headless by default (`--headless`: no window is ever shown; the recovery offer is answered with
MCP `recovery_answer`, arming and play go through MCP). `TDAW_USERTEST_WINDOW=1` runs the
windowed variant (dialog clicks, UI tree, screenshots).
"""
import glob, json, math, os, shutil, signal, struct, sys, threading, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import REPO, Session, crash_reports, launch_args  # noqa: E402

HEADLESS = os.environ.get("TDAW_USERTEST_WINDOW") != "1"
# the windowed run (with screenshots) keeps D119's report; the headless one goes with R27's
OUT = os.path.join(REPO, "docs", "tests", "r27-history" if HEADLESS else "crash-recovery", "crash-matrix" if HEADLESS else "")
Q = 705600  # ticks per quarter (project_get.ticks_per_quarter)


def write_wav(path, freq=220.0, secs=1.0, rate=48000):
    os.makedirs(os.path.dirname(path), exist_ok=True)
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


def tree_bytes(d):
    """Bytes of the files under `d` (the session folder holds the history of an Untitled project)."""
    n = 0
    for root, _, files in os.walk(d):
        for f in files:
            try:
                n += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return n


def no_media(p):
    return {k: v for k, v in p.items() if k != "media"}


def wait_for(fn, what, timeout=30.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = fn()
        if v:
            return v, time.time() - t0
        time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for {what}")


def main():
    matrix = []
    with Session("crash-recovery", OUT, args=["--headless"] if HEADLESS else []) as S:
        sc, home = S.scratch, S.home
        prefs = os.path.join(sc, "prefs")
        rec_root = os.path.join(prefs, "recovery")
        media_src = os.path.join(sc, "take.wav")
        write_wav(media_src)
        expected_pids = []
        # the Session's own instance is not used: every case launches its own with --prefs
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)
        log_path = os.path.join(home, "app.log")

        def launch(args=(), env=None):
            S.proc, S.m, folder = launch_args(S.binary, home, ["--prefs", prefs] + (["--headless"] if HEADLESS else []) + list(args), env)
            return folder

        def status():
            return S.call("status_get")["project"]

        def project():
            return strip(S.call("project_get"))

        def row(case, kill, expect, ok, detail=""):
            matrix.append({"case": case, "kill": kill, "expect": expect, "pass": bool(ok), "detail": str(detail)[:300]})
            return S.check(case, "matrix", ok, f"{kill} → {expect}: {detail}")

        def backed_up(step, timeout=30):
            st, secs = wait_for(lambda: (lambda s: s if s["backup_current"] else None)(status()), "backup", timeout)
            S.data.setdefault("backup_seconds", []).append(round(secs, 2))
            S.check(step, "backup.current", st["backup_written"] and st["unsaved"], f"backup of the unsaved state on disk {secs:.2f} s after the last edit (UI {st['backup_build_us']} µs, worker {st['backup_write_ms']:.1f} ms)")
            return st

        def kill(step, sig):
            pid = S.proc.pid
            S.proc.send_signal(sig)
            S.proc.wait(timeout=30)
            S.check(step, f"killed.{signal.Signals(sig).name}", S.proc.returncode == -sig, f"pid {pid} exit {S.proc.returncode}")
            if sig == signal.SIGSEGV:
                expected_pids.append(pid)
            return pid

        def quit_clean():
            pid = S.proc.pid
            S.proc.send_signal(signal.SIGINT)
            S.proc.wait(timeout=30)
            return pid

        def log_since(n):
            return open(log_path, errors="replace").read()[n:]

        def log_len():
            return len(open(log_path, errors="replace").read())

        def edit_states(edits):
            states = [project()]
            for e in edits:
                e()
                states.append(project())
            return states

        def recover(step, states, n_undo, answer="recover", untitled=False, check_undo=True):
            st, _ = wait_for(lambda: (lambda s: s if s.get("offer") else None)(status()), "offer")
            offer = st["offer"]
            S.check(step, "offer.shown", n_undo is None or offer["undo_steps"] == n_undo, f"offer for \"{offer['name']}\", {offer['undo_steps']} undo steps (expected {n_undo})")
            if HEADLESS:
                # no window: the offer is answered over MCP, as the dialog's button would
                S.check(step, "dialog.recovery", offer.get("name") is not None and "undo_steps" in offer, json.dumps(offer)[:200])
                S.call("recovery_answer", recover=(answer == "recover"))
            else:
                tree = S.tree()
                S.check(step, "dialog.recovery", "dialog.recovery.recover" in tree and "dialog.recovery.discard" in tree, json.dumps((tree.get("dialog.recovery") or {}).get("states"))[:200])
                S.shot(f"{step}-dialog")
                S.call("ui_click", id=f"dialog.recovery.{answer}")
            time.sleep(0.5)
            if answer == "discard":
                return status(), True
            st = status()
            S.check(step, "recovered.unsaved", st["unsaved"] and st["recovered"] and st.get("offer") is None, f"unsaved {st['unsaved']}, recovered {st['recovered']}, folder {st['folder']}")
            got = project()
            same = got == states[-1]
            S.check(step, "project.matches", same, f"{len(got.get('tracks', []))} tracks, {len(got.get('media', []))} media")
            if untitled:
                S.check(step, "untitled.folder", "/session-" in st["folder"], st["folder"])
            ok = same
            if check_undo and n_undo:
                checked = min(len(states) - 1, n_undo)
                for i in range(len(states) - 2, len(states) - 2 - checked, -1):
                    u = S.call("project_undo")
                    if not u.get("undone") or no_media(project()) != no_media(states[i]):
                        ok = False
                        S.check(step, f"undo.step{i}", False, f"after undo to state {i}: {json.dumps(project())[:300]}")
                        break
                older = sum(bool(S.call("project_undo").get("undone")) for _ in range(n_undo - checked)) if ok else 0
                ok = ok and older == n_undo - checked and not S.call("project_undo").get("undone")
                S.check(step, "undo.history", ok, f"{n_undo} undo steps: {checked} compared, {n_undo - checked} older present, none past them")
                for _ in range(n_undo):
                    S.call("project_redo")
                back = project() == states[-1]
                S.check(step, "redo.back", back, "redo returns to the recovered state")
                ok = ok and back
            if not HEADLESS:
                S.shot(f"{step}-recovered")
            return st, ok

        def own_dirs():
            return sorted(d for d in glob.glob(os.path.join(rec_root, "*")) if os.path.isdir(d))

        def manifests():
            return [d for d in own_dirs() if os.path.exists(os.path.join(d, "manifest.json"))]

        def background(fn):
            box = {}

            def run():
                try:
                    box["v"] = fn()
                except Exception as e:  # noqa: BLE001
                    box["err"] = str(e)
            t = threading.Thread(target=run, daemon=True)
            t.start()
            return t, box

        def wait_log(text, start, timeout=30):
            wait_for(lambda: text in log_since(start), text, timeout)

        tid = {}
        med = {}

        # ================= saved project: SIGKILL, then SIGSEGV, save, reopen
        song = os.path.join(sc, "Song.3daw")
        launch()
        S.call("project_save", path=song)
        st = status()
        S.check("saved", "clean.after.save", not st["unsaved"] and st["backup"] and not st["backup_written"], json.dumps(st)[:300])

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
        backed_up("saved")
        kill("saved", signal.SIGKILL)
        launch()
        _, ok = recover("saved", states, 4)
        row("saved", "SIGKILL after 4 edits", "project + 4 undo steps back, unsaved, in its own folder", ok and status()["folder"].rstrip("/") == song, status()["folder"])

        def b1():
            S.call("track_set_gain", track=tid["lead"], db=-12.0)

        def b2():
            tid["bass"] = S.call("track_add", name="Bass")["created"]

        states_b = edit_states([b1, b2])
        backed_up("saved-segv")
        start = log_len()
        kill("saved-segv", signal.SIGSEGV)
        S.check("saved-segv", "crash.handler", "3DAW crashed" in log_since(start), "the crash handler ran")
        launch()
        _, ok = recover("saved-segv", states_b, 6)
        row("saved-segv", "SIGSEGV (crash handler, then default action)", "6 undo steps (4 from the earlier recovery)", ok)
        S.call("project_save", path=song)
        st, _ = wait_for(lambda: (lambda s: s if not s["unsaved"] and not s["backup_written"] else None)(status()), "save clears the backup")
        mine = os.path.join(rec_root, str(S.proc.pid))
        cleared = not st["recovered"] and os.listdir(mine) == ["lock"]
        S.check("saved-segv", "save.clears", cleared, f"after save: {os.listdir(mine)}")
        want = project()
        pid = quit_clean()
        gone = not os.path.exists(os.path.join(rec_root, str(pid)))
        S.check("saved-segv", "clean.quit.removes", gone, f"recovery folders left: {[os.path.basename(d) for d in own_dirs()]}")
        launch(["--project", song])
        reopened = project() == want and status().get("offer") is None
        row("reopen", "recovered, saved, quit, reopened", "the saved file is the recovered project; nothing offered", reopened and cleared and gone, f"{len(want.get('tracks', []))} tracks")
        quit_clean()

        # ================= untitled project with a recorded take; $TMPDIR wiped
        launch(env={"TDAW_FAKE_INPUT": "1"})
        untitled_folder = status()["folder"]

        def c1():
            tid["vox"] = S.call("track_add", name="Vox")["created"]

        def arm(track, on):
            if HEADLESS:
                S.call("track_set_arm", track=track, on=on)
            else:
                S.call("ui_click", id=f"arrangement.track.{track}.header.arm")

        def play_toggle(on):
            if HEADLESS:
                S.call("transport_play" if on else "transport_stop")
            else:
                S.call("ui_key", key="space")

        def c2():
            arm(tid["vox"], True)
            S.call("transport_locate", tick=0)
            S.call("transport_record", on=True)
            play_toggle(True)
            for _ in range(10):
                S.call("engine_advance", samples=4800)
            play_toggle(False)
            S.call("transport_record", on=False)
            wait_for(lambda: any(t["id"] == tid["vox"] and t["clips"] for t in S.call("project_get")["tracks"]) or (S.call("engine_advance", samples=512) and None), "take committed")
            arm(tid["vox"], False)

        def c3():
            S.call("track_set_gain", track=tid["vox"], db=-3.0)

        states_c = edit_states([c1, c2, c3])
        n_undo_c = 0
        while S.call("project_undo").get("undone"):
            n_undo_c += 1
        for _ in range(n_undo_c):
            S.call("project_redo")
        backed_up("untitled")
        kill("untitled", signal.SIGKILL)
        if os.path.basename(os.path.dirname(untitled_folder)).startswith("session-"):
            shutil.rmtree(os.path.dirname(untitled_folder), ignore_errors=True)  # this test's own instance's temp folder
        launch()
        st, ok = recover("untitled", states_c, n_undo_c, untitled=True, check_undo=False)
        takes = S.call("project_get")["media"]
        mdir = os.path.join(st["folder"], "media")
        files = os.listdir(mdir) if os.path.isdir(mdir) else []
        ok = ok and len(takes) == 1 and len(files) == 1 and st["missing_media"] == 0
        row("untitled", "SIGKILL; $TMPDIR session folder deleted", "the recorded take comes back from the backup's own copy", ok, f"media {[m['path'] for m in takes]}, files {files}, missing {st['missing_media']}")
        quit_clean()

        # ================= SIGKILL while recording
        launch(env={"TDAW_FAKE_INPUT": "1"})

        def d1():
            tid["gtr"] = S.call("track_add", name="Guitar")["created"]

        states_d = edit_states([d1])
        backed_up("record")
        arm(tid["gtr"], True)
        S.call("transport_record", on=True)
        play_toggle(True)
        for _ in range(8):
            S.call("engine_advance", samples=4800)
        recording = S.call("status_get").get("recording")
        S.check("record", "was.recording", recording, "status_get.recording before the kill")
        kill("record", signal.SIGKILL)
        launch()
        _, ok = recover("record", states_d, None, check_undo=False)
        row("record", "SIGKILL mid-take", "the state before the take; the unfinished take is not referenced; no crash", ok and recording)
        quit_clean()

        # ================= killed during a save (paused there) and crashing there
        for mode in ("pause", "crash"):
            name = f"save-{mode}"
            proj = os.path.join(sc, f"Save{mode.title()}.3daw")
            launch(env={"TDAW_TEST_CRASH": f"save:{mode}:2"})
            S.call("project_save", path=proj)  # the first save goes through
            saved_json = open(os.path.join(proj, "project.json")).read()

            def e1():
                S.call("track_add", name="After save")

            states_e = edit_states([e1])
            backed_up(name)
            start = log_len()
            t, box = background(lambda: S.call("project_save", path=proj))
            if mode == "pause":
                wait_log("test hook: paused at save", start)
                kill(name, signal.SIGKILL)
            else:
                wait_log("test hook: crashing at save", start)
                S.proc.wait(timeout=30)
                expected_pids.append(S.proc.pid)
                S.check(name, "crashed", S.proc.returncode == -signal.SIGSEGV, f"exit {S.proc.returncode}")
            t.join(timeout=10)
            now_json = open(os.path.join(proj, "project.json")).read()
            intact = now_json == saved_json and bool(json.loads(now_json))
            S.check(name, "project.json.intact", intact, "the last saved project.json, whole")
            launch()
            _, ok = recover(name, states_e, 1)
            row(name, "SIGKILL while saving" if mode == "pause" else "SIGSEGV while saving", "saved file untouched; the unsaved edit recovered", ok and intact)
            quit_clean()

        # ================= killed while a backup is being written
        launch(env={"TDAW_TEST_CRASH": "snapshot:pause:2"})

        def f1():
            S.call("track_add", name="First")

        states_f = edit_states([f1])
        backed_up("snapshot")
        start = log_len()
        S.call("track_add", name="Second")
        states_f.append(project())
        wait_log("test hook: paused at snapshot", start)
        kill("snapshot", signal.SIGKILL)
        debris = sorted(os.path.relpath(p, rec_root) for p in glob.glob(os.path.join(rec_root, "*", "**", "*"), recursive=True) if os.path.isfile(p))
        launch()
        _, ok = recover("snapshot", states_f, 2)
        row("snapshot", "SIGKILL between a backup's history records and its refs + manifest", "the newest complete step (2 steps: the records were on disk, refs and manifest not yet)", ok, f"files at the kill: {debris}")
        quit_clean()

        # ================= killed during a long render
        launch(env={"TDAW_TEST_CRASH": "render:pause"})

        def g1():
            tid["r"] = S.call("track_add", name="Render me")["created"]

        def g2():
            m = S.call("media_import", path=media_src)["media"]
            S.call("clip_add", track=tid["r"], media=m, start=0, length=4 * Q, name="r")

        states_g = edit_states([g1, g2])
        backed_up("render")
        start = log_len()
        t, box = background(lambda: S.call("render_offline", start=0, end=400 * Q, path=os.path.join(sc, "long.wav")))
        wait_log("test hook: paused at render", start)
        kill("render", signal.SIGKILL)
        t.join(timeout=10)
        launch()
        _, ok = recover("render", states_g, 2)
        row("render", "SIGKILL during render_offline", "edits recovered; the render is simply not there", ok)
        quit_clean()

        # ================= a project with missing media
        miss = os.path.join(sc, "Missing.3daw")
        launch()
        tmi = S.call("track_add", name="Drums")["created"]
        unique = os.path.join(sc, "only here", "loop.wav")  # no copy of it anywhere else
        write_wav(unique, 555.0, 0.7)
        mm = S.call("media_import", path=unique)["media"]
        S.call("clip_add", track=tmi, media=mm, start=0, length=2 * Q, name="loop")
        S.call("project_save", path=miss)
        quit_clean()
        for f in glob.glob(os.path.join(miss, "media", "*")):
            os.remove(f)
        shutil.rmtree(os.path.dirname(unique))
        launch(["--project", miss])
        S.check("missing", "opened.offline", status()["missing_media"] == 1, json.dumps(S.call("media_missing")["media"])[:200])
        S.call("media_missing", op="close")

        def h1():
            S.call("track_set_gain", track=tmi, db=-9.0)

        states_h = edit_states([h1])
        backed_up("missing")
        kill("missing", signal.SIGKILL)
        launch()
        # R27: undo survives quit and reopen: the 2 steps made before the save (track, clip; the
        # import is not a step) come back too, after the 1 edited since
        _, ok = recover("missing", states_h, 3)
        time.sleep(0.5)
        st = status()
        dlg = True if HEADLESS else "dialog.missing" in S.tree()  # headless: no dialog to show
        row("missing", "SIGKILL with media missing", "recovered, the clip offline, then the missing media dialog", ok and st["missing_media"] == 1 and dlg, f"missing_media {st['missing_media']}, dialog {dlg}")
        S.call("media_missing", op="close")
        quit_clean()

        # ================= a crash during the recovery itself
        launch()

        def i1():
            S.call("track_add", name="Survivor")

        def i2():
            S.call("project_set_tempo", bpm=133)

        states_i = edit_states([i1, i2])
        backed_up("again")
        kill("again", signal.SIGKILL)
        launch(env={"TDAW_TEST_CRASH": "recover"})
        wait_for(lambda: (lambda s: s if s.get("offer") else None)(status()), "offer")
        start = log_len()
        try:
            if HEADLESS:
                S.call("recovery_answer", recover=True)
            else:
                S.call("ui_click", id="dialog.recovery.recover")
        except Exception:  # noqa: BLE001
            pass
        S.proc.wait(timeout=30)
        expected_pids.append(S.proc.pid)
        S.check("again", "crashed.while.recovering", S.proc.returncode == -signal.SIGSEGV and "crashing at recover" in log_since(start), f"exit {S.proc.returncode}")
        launch()
        _, ok = recover("again", states_i, 2)
        row("again", "SIGSEGV while recovering", "offered again on the next launch, recovered whole", ok)
        quit_clean()

        # ================= read-only recovery folder; a backup failing mid-session
        os.makedirs(rec_root, exist_ok=True)
        leftovers = own_dirs()
        os.chmod(rec_root, 0o555)
        try:
            launch()
            st = status()
            msg = S.call("status_get").get("message") or ""
            S.call("track_add", name="No backup")
            alive = S.call("status_get") is not None
            row("readonly", "recovery folder read-only at launch", "the app runs; backups off and said so", not st["backup"] and "Crash recovery is off" in msg and alive, f"backup {st['backup']}; message: {msg}")
            quit_clean()
        finally:
            os.chmod(rec_root, 0o755)
        launch()
        S.call("track_add", name="One")
        backed_up("readonly")
        mine = os.path.join(rec_root, str(S.proc.pid))
        before = json.load(open(os.path.join(mine, "manifest.json")))
        os.chmod(mine, 0o555)
        try:
            S.call("track_add", name="Two")
            st, _ = wait_for(lambda: (lambda s: s if s["backup_failing"] else None)(status()), "backup failing", 15)
            msg = S.call("status_get").get("message") or ""
            kept = json.load(open(os.path.join(mine, "manifest.json"))) == before
        finally:
            os.chmod(mine, 0o755)
        S.call("track_add", name="Three")
        st2 = backed_up("readonly-again")
        row("readonly", "backup folder becomes unwritable (as when the disk is full)", "warned, last good backup kept, written again once writable", st["backup_failing"] and "failed" in msg and kept and not st2["backup_failing"], f"message: {msg}")
        quit_clean()
        S.check("readonly", "no.leftovers", own_dirs() == leftovers, f"{[os.path.basename(d) for d in own_dirs()]}")

        # ================= two instances at once
        launch()
        S.call("project_save", path=os.path.join(sc, "TwoA.3daw"))
        S.call("track_add", name="A only")
        states_x = [project()]
        backed_up("two")
        X = (S.proc, S.m)
        launch()
        S.call("project_save", path=os.path.join(sc, "TwoB.3daw"))
        S.call("track_add", name="B only")
        backed_up("two-b")
        Y = (S.proc, S.m)
        S.proc, S.m = X
        kill("two", signal.SIGKILL)
        launch()
        st, _ = wait_for(lambda: (lambda s: s if s.get("offer") else None)(status()), "offer")
        offered = st["offer"]["name"]
        _, ok = recover("two", states_x, 1, check_undo=False)
        Z = (S.proc, S.m)
        S.proc, S.m = Y
        y_ok = status()["backup_current"]
        ydir = os.path.join(rec_root, str(Y[0].pid))
        quit_clean()
        S.proc, S.m = Z
        row("two", "two instances, one SIGKILLed", "only the killed one's work is offered; the other keeps its backup until its clean quit", offered == "TwoA" and ok and y_ok and not os.path.exists(ydir), f"offered {offered}")
        quit_clean()

        # ================= large project
        launch()
        t0 = time.time()
        tracks = [S.call("track_add", name=f"T{i}")["created"] for i in range(64)]
        mlarge = S.call("media_import", path=media_src)["media"]
        for t in tracks:
            for k in range(16):
                S.call("clip_add", track=t, media=mlarge, start=k * 2 * Q, length=Q, name=f"c{k}")
        build_s = time.time() - t0
        backed_up("large", 60)
        # UI stall: status_get round trips while backups are written for a stream of edits
        lat = []
        for k in range(40):
            S.call("track_set_gain", track=tracks[k % 64], db=-float(k % 12 + 1))
            t1 = time.time()
            S.call("status_get")
            lat.append((time.time() - t1) * 1000)
        st, secs2 = wait_for(lambda: (lambda s: s if s["backup_current"] else None)(status()), "backup", 60)
        big = project()
        size = tree_bytes(os.path.join(rec_root, str(S.proc.pid)))
        hist_size = tree_bytes(os.path.join(rec_root, str(S.proc.pid), "history"))
        S.data["large"] = {"tracks": len(big["tracks"]), "clips": sum(len(t["clips"]) for t in big["tracks"]), "build_s": round(build_s, 1), "backup_after_last_edit_s": round(secs2, 2),
                           "backup_build_us": st["backup_build_us"], "backup_write_ms": st["backup_write_ms"], "status_ms_p50": round(sorted(lat)[len(lat) // 2], 1), "status_ms_max": round(max(lat), 1), "backup_bytes": size, "history_bytes": hist_size,
                           "steps": len(tracks) + len(tracks) * 16 + 40}
        kill("large", signal.SIGKILL)
        launch()
        # R27: the offer and the dialog say every step comes back, none dropped
        L = S.data["large"]
        st0, _ = wait_for(lambda: (lambda s: s if s.get("offer") else None)(status()), "offer")
        dstates = {"undo_steps": st0["offer"].get("undo_steps"), "undo_dropped": st0["offer"].get("undo_dropped")} if HEADLESS else (S.tree().get("dialog.recovery") or {}).get("states") or {}
        S.check("large", "dialog.steps", st0["offer"].get("undo_steps") == L["steps"] and st0["offer"].get("undo_dropped") == 0 and dstates.get("undo_dropped") == 0 and dstates.get("undo_steps") == L["steps"],
                f"offer {json.dumps(st0['offer'])}; dialog states {json.dumps(dstates)}")
        t_rec = time.time()
        _, ok = recover("large", [big], L["steps"], check_undo=False)
        L["recover_s"] = round(time.time() - t_rec, 2)
        n = 0
        t_undo = time.time()
        while n < L["steps"] + 5 and S.call("project_undo").get("undone"):
            n += 1
        L["undo_all_s"] = round(time.time() - t_undo, 2)
        L["undo_after_recover"] = n
        S.check("large", "backup.small", L["backup_bytes"] < 2 * 1024 * 1024, f"{L['backup_bytes'] // 1024} KiB for {L['steps']} steps (target < 2 MiB)")
        row("large", f"SIGKILL with {L['tracks']} tracks / {L['clips']} clips, {L['steps']} undo steps", "recovered with every undo step (R27; D124's cap retired); backup < 2 MiB; no UI stall", ok and n == L["steps"] and L["status_ms_max"] < 250 and L["backup_bytes"] < 2 * 1024 * 1024,
            f"backup {L['backup_after_last_edit_s']} s after the last edit, UI {L['backup_build_us']} µs, worker {L['backup_write_ms']:.1f} ms, {L['backup_bytes'] // 1024} KiB ({L['history_bytes'] // 1024} KiB history); status_get p50 {L['status_ms_p50']} ms max {L['status_ms_max']} ms; {n} undo steps")
        quit_clean()

        # ================= discard, and a clean quit leaves nothing
        launch()
        S.call("track_add", name="Scratch")
        backed_up("discard")
        kill("discard", signal.SIGKILL)
        launch()
        st, _ = recover("discard", None, None, answer="discard")
        names = [t["name"] for t in S.call("project_get")["tracks"]]
        row("discard", "SIGKILL, then Discard", "backup deleted, the app starts empty", "Scratch" not in names and not manifests() and not st["unsaved"], f"tracks {names}")
        quit_clean()
        launch()
        clean = status().get("offer") is None and (HEADLESS or "dialog.recovery" not in S.tree())
        row("clean", "clean quit (SIGINT)", "nothing offered at the next launch", clean)

        # SIGSEGV leaves macOS crash reports (they may appear a while later): ours are expected
        found = set()
        for _ in range(60):
            for f in crash_reports() - S.crashes0:
                try:
                    head = open(f, errors="replace").read(4096).replace(" ", "")
                except OSError:
                    continue
                if any(f'"pid":{p}' in head for p in expected_pids):
                    found.add(f)
            if len(found) >= len(expected_pids):
                break
            time.sleep(0.5)
        S.data["expected_crash_reports"] = sorted(os.path.basename(x) for x in found)
        S.crashes0 |= found
        S.data["matrix"] = matrix

    bs = S.data.get("backup_seconds", [])
    L = S.data.get("large", {})
    table = ["| Case | Kill point | Expected | Result | Detail |", "|---|---|---|---|---|"] + [f"| {m['case']} | {m['kill']} | {m['expect']} | {'pass' if m['pass'] else '**FAIL**'} | {m['detail'].replace('|', '/')} |" for m in matrix]
    return S.write_report(
        "D119 crash recovery",
        "Each case launches its own 3DAW (scratch HOME and `--prefs`, `--no-audio --no-plugin-scan`" + (", `--headless`: no window; the offer is answered with MCP `recovery_answer`" if HEADLESS else "") + "; `TDAW_FAKE_INPUT=1` where a take is recorded), edits over MCP, waits until `status_get.project.backup_current`, kills it, relaunches, answers the recovery offer and compares `project_get` with the states recorded before the crash, step by step through undo. Exact kill points use the test-run crash hooks (`TDAW_TEST_CRASH=save|snapshot|render|recover[:pause|crash][:N]`, active only with `--prefs`).\n\n## Case matrix\n\n" + "\n".join(table),
        [f"Backups were current {min(bs):.2f}–{max(bs):.2f} s after the last edit (debounce 0.3 s, at most one every 2 s, written on a worker)." if bs else "no backup timings",
         f"Large project ({L.get('tracks')} tracks, {L.get('clips')} clips, {L.get('steps')} undo steps, all in the backup): UI-thread cost {L.get('backup_build_us')} µs per backup, worker {L.get('backup_write_ms', 0):.1f} ms, {L.get('backup_bytes', 0) // 1024} KiB on disk ({L.get('history_bytes', 0) // 1024} KiB of it the history); status_get round trip p50 {L.get('status_ms_p50')} ms, max {L.get('status_ms_max')} ms during backups; recover {L.get('recover_s')} s, undo of all {L.get('undo_after_recover')} steps over MCP {L.get('undo_all_s')} s." if L else "no large-project numbers",
         f"R27 A/B, same large project: D119 (all 200 steps, 227731 KiB = 222 MiB), D124 (last 30 steps, 37358 KiB); R27: every one of the {L.get('steps')} steps in {L.get('backup_bytes', 0) // 1024} KiB ({L.get('backup_bytes', 0) / (37358 * 1024):.1%} of D124), backup {L.get('backup_after_last_edit_s')} s after the last edit." if L else "no R27 numbers",
         "The crash handler does not write a backup (not async-signal-safe); a crash loses at most the edits of the last ~2 s. The backup is the project history (R27 H2): appended records, one fsync per file per backup.",
         "SIGSEGV cases leave macOS crash reports (`3daw-*.ips`) by design; listed in results.json, not counted as failures."],
    )


if __name__ == "__main__":
    sys.exit(main())
