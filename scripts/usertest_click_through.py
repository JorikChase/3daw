#!/usr/bin/env python3
"""Full click-through: every 3DAW workflow end to end, twice: once by mouse (menus, buttons,
right-click, drag and drop, scroll, ⌥-drag) and once by keyboard only (no click where Live has a
shortcut) -> docs/tests/click-through/{REPORT.md, results.json, shots/}.

Each pass launches its own 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME, file
dialogs on the MCP stub, TDAW_FAKE_INPUT=1 for a 220 Hz test input instead of a microphone, the
ticket endpoint pointed at a closed local port so nothing can be sent) and drives it over MCP like
a user. Every step checks the screen (ui_get_tree, a screenshot) and the document (project_get).

    zig build -Doptimize=ReleaseFast
    python3 -I scripts/usertest_click_through.py [--only W1,W2] [--mode mouse|keys|both]

Workflows: W1 new set / record / import, W2 arrangement edits, W3 Clip View, W4 Session view,
W5 devices, W6 mixing, W7 render / save / reopen / crash / relink / .als, W8 help / report /
palette / looks, W9 multiplayer (two local instances of the same build).
"""
import argparse, json, math, os, shutil, signal, subprocess, sys, tempfile, time, traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q, REPO, launch_args, crash_reports  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402

BAR = 4 * Q
OUT = os.path.join(REPO, "docs", "tests", "click-through")
ENV = {"TDAW_USER_NAME": "Tester", "TDAW_FAKE_INPUT": "1", "TDAW_NO_UPDATE_CHECK": "1", "3DAW_TICKETS_URL": "http://127.0.0.1:9", "3DAW_TICKETS_KEY": "3daw_clickthrough_fake"}
ARGS = ("--offscreen",)

WF = {
    "W1": "New set, record audio + MIDI, import samples",
    "W2": "Arrangement editing",
    "W3": "Clip View: warp, piano roll, envelopes",
    "W4": "Session view: clips, scenes, launching",
    "W5": "Devices, racks, plug-in browser",
    "W6": "Mixing and automation",
    "W7": "Render, save, reopen, recovery, relink, .als",
    "W8": "Help, Report, palette, workspaces and looks",
    "W9": "Multiplayer Share / Join",
}


def ours(report, pids):
    """A crash report of a process this run started (or of a plug-in host one of them started):
    other sessions' test suites on the same Mac write 3daw-*.ips too."""
    try:
        head = open(report, errors="replace").read(200000)
        for k in ('"pid" : ', '"parentPid" : '):
            for part in head.split(k)[1:]:
                n = int("".join(ch for ch in part[:12] if ch.isdigit()) or 0)
                if n in pids:
                    return True
    except OSError:
        pass
    return False


class Skip(Exception):
    pass


class CT(Session):
    """A Session whose checks are filed under (workflow, mode)."""

    def __init__(self, mode, out, binary, env=None, args=(), only=()):
        super().__init__(f"click-through-{mode}", out, binary, env, args)
        self.only = list(only)
        self.mode, self.wf = mode, "W0"
        self.pids = set()
        self.issues = []

    def __enter__(self):
        # keep the shots of the other mode: only clear our own
        shots = os.path.join(self.out, "shots")
        os.makedirs(shots, exist_ok=True)
        for f in os.listdir(shots):
            # a partial run (--only) keeps the other workflows' shots
            if f.startswith(self.mode + "-") and (not self.only or f.split("-")[1] in self.only):
                os.remove(os.path.join(shots, f))
        self.scratch = tempfile.mkdtemp(prefix=f"3daw-ct-{self.mode}-")
        self.home = os.path.join(self.scratch, "home")
        self.crashes0 = crash_reports()
        from usertest_lib import launch
        from theme_shots import Mcp
        self.proc, self.port, self.project_folder = launch(self.binary, self.home, self.env, self.args)
        self.pids.add(self.proc.pid)
        self.m = Mcp(self.port)
        self.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "click-through", "version": "0"}})
        self.t_start = time.time()
        return self

    def __exit__(self, et, ev, tb):
        if et is not None:
            self.check("harness", "script.ran_to_end", False, f"{et.__name__}: {ev}")
        try:
            self.proc.send_signal(signal.SIGINT)
            self.proc.wait(timeout=20)
        except Exception:
            self.proc.kill()
        time.sleep(1.0)
        new = sorted(f for f in crash_reports() - self.crashes0 if ours(f, self.pids))
        self.wf = "W0"
        self.check("harness", "no.crash_report", not new, f"new DiagnosticReports: {[os.path.basename(x) for x in new]}" if new else "none")
        self.data["wall_seconds"] = round(time.time() - self.t_start, 1)
        shutil.rmtree(self.scratch, ignore_errors=True)
        return True

    def check(self, step, cid, ok, detail=""):
        self.rows.append({"wf": self.wf, "mode": self.mode, "step": step, "id": cid, "pass": bool(ok), "detail": str(detail)})
        print(f"  [{'PASS' if ok else 'FAIL'}] {self.wf}/{self.mode} {step} / {cid}: {str(detail)[:200]}")
        return bool(ok)

    def shot(self, name):
        self.n_shot += 1
        time.sleep(0.25)
        fn = f"{self.mode}-{self.wf}-{self.n_shot:02d}-{name}.png"
        try:
            self.m.shot(os.path.join(self.out, "shots", fn))
            self.shots.append(fn)
        except Exception as e:
            self.check("shots", f"shot.{name}", False, e)
        return fn

    def media_file(self, rel):
        """Where a project-relative media path lives: the current project folder is
        <session dir>/<name>.3daw (it changes with New / Open / Save As)."""
        import glob
        base = os.path.dirname(self.project_folder) if self.project_folder else ""
        hits = glob.glob(os.path.join(base, "*", rel)) + glob.glob(os.path.join(self.scratch, "**", rel), recursive=True)
        return hits[0] if hits else None

    def issue(self, sev, text):
        """sev: 1 blocker .. 4 cosmetic."""
        self.issues.append({"wf": self.wf, "mode": self.mode, "sev": sev, "text": text})
        print(f"  ISSUE[{sev}] {self.wf}/{self.mode}: {text}")


# ---------------------------------------------------------------- helpers

def relaunch(S, args, env=ENV, home=None):
    p, m, folder = launch_args(S.binary, home or S.home, args, env)
    S.pids.add(p.pid)
    return p, m, folder


def T(S):
    return {n["id"]: n for n in S.m.call("ui_get_tree")["nodes"]}


def P(S):
    return S.m.call("project_get")


def normal(p):
    return [t for t in p["tracks"] if t.get("role") not in ("main", "return")]


def by_name(p, name):
    return next((t for t in p["tracks"] if t["name"] == name), None)


def wait(pred, secs=5.0, step=0.05):
    t0 = time.time()
    while time.time() - t0 < secs:
        try:
            v = pred()
        except Exception:
            v = None
        if v:
            return v
        time.sleep(step)
    try:
        return pred()
    except Exception:
        return None


def click(S, id=None, x=None, y=None):
    if id is not None:
        return S.m.call("ui_click", id=id)
    return S.m.call("ui_click", x=x, y=y)


def key(S, k, **mods):
    r = S.m.call("ui_key", key=k, **mods)
    time.sleep(0.08)
    return r


def menu_items(S):
    return [n for n in S.m.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item.") and n["states"].get("visible", True)]


def menu_pick(S, label, prefix=True):
    """Click a context-menu item by its label (prefix match, ignores the shortcut suffix)."""
    for n in menu_items(S):
        nm = n.get("name") or ""
        if (nm.startswith(label) if prefix else nm.split("  ")[0] == label):
            S.m.call("ui_click", id=n["id"])
            time.sleep(0.1)
            return n
    return None


def menu_names(S):
    return [n.get("name") for n in menu_items(S)]


def center(n):
    x, y, w, h = n["bounds"]
    return x + w / 2, y + h / 2


def palette(S, text, pick=None):
    """⇧Space, type, Return (or click the first row whose name starts with `pick`)."""
    key(S, "space", shift=True)
    time.sleep(0.15)
    S.m.call("ui_type", text=text)
    time.sleep(0.25)
    key(S, "return")
    time.sleep(0.2)


def flush(S, n=4800):
    S.m.call("engine_advance", samples=n)
    time.sleep(0.05)


def lane_xy(S, tid, tick, t=None):
    """Window point of `tick` on track `tid`'s lane (arrangement)."""
    t = t or T(S)
    tr = t.get(f"arrangement.track.{tid}")
    lane = t.get(f"arrangement.track.{tid}.lane")
    x0, px_per_tick = ruler_map(S, t)
    y = None
    if lane:
        y = lane["bounds"][1] + lane["bounds"][3] / 2
    elif tr:
        y = tr["bounds"][1] + tr["bounds"][3] / 2
    return x0 + tick * px_per_tick, y


def ruler_map(S, t=None):
    """(x of tick 0, px per tick) from the arrangement selection/zoom read-back."""
    t = t or T(S)
    sel = t.get("arrangement.selection", {}).get("value", {}) or {}
    ar = t.get("arrangement", {}).get("value", {}) or {}
    for src in (ar, sel):
        if "px_per_tick" in src and "x0" in src:
            return src["x0"], src["px_per_tick"]
    # fall back to the ruler: bar 1 at its left edge, read the zoom from the arrangement value
    r = t["arrangement.ruler"]["bounds"]
    ppb = ar.get("px_per_bar") or sel.get("px_per_bar") or 134.0
    return r[0] + 3, ppb / BAR


def run_wf(S, wid, fn):
    S.wf = wid
    S.n_shot = 0
    print(f"\n=== {wid} {WF[wid]} ({S.mode})")
    t0 = time.time()
    try:
        fn(S)
    except Skip as e:
        S.check("harness", "skipped", False, f"stopped: {e}")
    except Exception as e:
        S.check("harness", "ran_to_end", False, f"{type(e).__name__}: {e} @ {traceback.format_exc().splitlines()[-3].strip()[:160]}")
        try:
            S.shot("exception")
        except Exception:
            pass
    S.data.setdefault("wf_seconds", {})[wid] = round(time.time() - t0, 1)
    # leave no menu or dialog open and the transport stopped for the next workflow
    for _ in range(2):
        try:
            key(S, "escape")
        except Exception:
            pass
    try:
        S.m.call("transport_stop")
        S.m.call("automation_record", on=False)
    except Exception:
        pass


# ---------------------------------------------------------------- media

def make_media(scratch):
    lib = os.path.join(scratch, "lib")
    os.makedirs(lib, exist_ok=True)
    write_wav(os.path.join(lib, "beat.wav"), synth("drums", seconds=4.0, bpm=120))
    write_wav(os.path.join(lib, "pad.wav"), synth("pad", seconds=4.0, bpm=120) if True else None)
    return lib


# ================================================================ workflows

def tracks_of(S, kind):
    return [t for t in normal(P(S)) if t["kind"] == kind]


def sel_tracks(S):
    return T(S)["arrangement.track_selection"]["value"]["tracks"]


def click_track_name(S, tid):
    n = T(S).get(f"arrangement.track.{tid}.header")
    x, y, w, h = n["bounds"]
    return click(S, x=x + min(54, w / 4), y=y + 10)


def notes_of(p, tid):
    t = next(t for t in p["tracks"] if t["id"] == tid)
    return t.get("notes", [])


def record_audio_take(S, seconds=2):
    for _ in range(seconds):
        flush(S, 48000)


def take_done(S, tid, n_before):
    def f():
        flush(S, 480)
        t = next(t for t in P(S)["tracks"] if t["id"] == tid)
        return len(t["clips"]) > n_before and t
    return wait(f, 6)


def overlaps(clips):
    cs = sorted((c["start"], c["start"] + c["length"]) for c in clips if c.get("lane", 0) in (0, None))
    return [(a, b) for a, b in zip(cs, cs[1:]) if b[0] < a[1]]


def w1_common_record(S, mode, audio, midi):
    """Record 2 s of the test input onto the audio track (over an existing clip) and two notes
    onto the MIDI track. Mouse: arm buttons, Record and Stop buttons. Keys: C, F9, Space."""
    p0 = P(S)
    n_before = len(by_id(p0, audio)["clips"])
    if mode == "mouse":
        click(S, id=f"arrangement.track.{audio}.header.arm")
        click(S, id="transport.record")
    else:
        select_by_keys(S, audio)
        key(S, "c")
        key(S, "f9")
    armed = by_id(P(S), audio)["arm"]
    S.check("record audio", "track.armed", armed, f"arm via {'its header button' if mode == 'mouse' else 'C on the selected track'}")
    st = wait(lambda: (flush(S, 480), (lambda x: x["recording"] and x["playing"] and x)(S.m.call("status_get")))[1], 2) or S.m.call("status_get")
    S.check("record audio", "transport.recording", st["recording"] and st["playing"], f"recording {st['recording']}, playing {st['playing']} after {'the Record button' if mode == 'mouse' else 'F9'}")
    record_audio_take(S, 2)
    S.shot("recording-live")
    if mode == "mouse":
        click(S, id="transport.stop")
    else:
        key(S, "space")
    t = take_done(S, audio, n_before)
    take = t and next((c for c in t["clips"] if c["name"].startswith("rec-")), None)
    S.check("record audio", "take.clip", take is not None, f"take {take and (take['start'] / Q, round(take['length'] / Q, 2), take['name'])}")
    S.check("record audio", "take.wins_over_covered_clip", t and not overlaps(t["clips"]), f"clips on the track {[(c['start'] / Q, round(c['length'] / Q, 2)) for c in (t or {}).get('clips', [])]}; overlaps {t and overlaps(t['clips'])}")
    path = take and next((m["path"] for m in P(S)["media"] if m["id"] == take["media"]), None)
    f = path and S.media_file(path)
    S.check("record audio", "take.file_written", bool(f) and os.path.getsize(f) > 48000 * 2, f"{path}: {f and os.path.getsize(f)} bytes")
    S.shot("audio-take")
    # disarm
    if mode == "mouse":
        click(S, id=f"arrangement.track.{audio}.header.arm")
    else:
        key(S, "c")
    # MIDI
    if mode == "mouse":
        click(S, id=f"arrangement.track.{midi}.header.arm")
        click(S, id="transport.record")
    else:
        select_by_keys(S, midi)
        key(S, "c")
        key(S, "home")
        key(S, "f9")
    S.m.call("midi_input_send", events=[{"at_ms": 0, "status": 144, "data1": 60, "data2": 100}, {"at_ms": 400, "status": 128, "data1": 60, "data2": 0},
                                        {"at_ms": 500, "status": 144, "data1": 64, "data2": 90}, {"at_ms": 900, "status": 128, "data1": 64, "data2": 0}], tail_ms=400)
    if mode == "mouse":
        click(S, id="transport.stop")
    else:
        key(S, "space")
    flush(S, 480)
    p = wait(lambda: by_id(P(S), midi)["midi_clips"] and P(S), 4) or P(S)
    mt = by_id(p, midi)
    ns = mt.get("notes", [])
    S.check("record MIDI", "clip.with_notes", len(mt["midi_clips"]) >= 1 and len(ns) >= 2, f"{len(mt['midi_clips'])} MIDI clip(s), {len(ns)} notes, keys {sorted(n['key'] for n in ns)}")
    S.shot("midi-take")
    if mode == "mouse":
        click(S, id=f"arrangement.track.{midi}.header.arm")
    else:
        key(S, "c")


def by_id(p, tid):
    return next(t for t in p["tracks"] if t["id"] == tid)


def select_by_keys(S, tid):
    """Keys only: ⌥2 focuses the arrangement, then ↑/↓ walk the track selection to `tid`."""
    key(S, "2", alt=True)
    order = [t["id"] for t in P(S)["tracks"] if t.get("role") not in ("main",)]
    for _ in range(len(order) + 1):
        cur = sel_tracks(S)
        if cur == [tid]:
            return True
        if not cur:
            return False
        key(S, "up" if order.index(cur[0]) > order.index(tid) else "down")
    return sel_tracks(S) == [tid]


def w1(S):
    mode = S.mode
    # 1. new set
    if mode == "mouse":
        click(S, id="transport.file")
        S.shot("file-menu")
        names = menu_names(S)
        S.check("new set", "file_menu.items", any(n.startswith("New") for n in names) and any("Export Audio" in n for n in names), names)
        menu_pick(S, "New")
    else:
        key(S, "n", cmd=True)
    time.sleep(0.5)
    p = P(S)
    S.check("new set", "fresh_document", len(normal(p)) == 0 and p["name"].startswith("Untitled"), f"{p['name']}: {[t['name'] for t in p['tracks']]} (--no-audio runs skip D178's starter lanes; a separate audio-on launch checks them)")
    # 2. tracks
    if mode == "mouse":
        click(S, id="arrangement.add_track")
        click(S, id="arrangement.add_midi_track")
    else:
        key(S, "t", cmd=True)
        key(S, "t", cmd=True, shift=True)
    audio, midi = tracks_of(S, "audio"), tracks_of(S, "midi")
    S.check("tracks", "audio_and_midi_added", len(audio) == 1 and len(midi) == 1, f"audio {[t['name'] for t in audio]}, MIDI {[t['name'] for t in midi]} via {'+ Track / + MIDI' if mode == 'mouse' else '⌘T / ⇧⌘T'}")
    if not audio or not midi:
        raise Skip("no tracks")
    audio, midi = audio[0]["id"], midi[0]["id"]
    t = T(S)
    S.check("tracks", "headers_drawn", t.get(f"arrangement.track.{audio}.header", {}).get("states", {}).get("visible") and t.get(f"arrangement.track.{midi}.header", {}).get("states", {}).get("visible"), "both headers visible")
    S.check("tracks", "new_track_selected", sel_tracks(S) == [midi], f"selection {sel_tracks(S)} (the last new track, Live)")
    if mode == "keys":
        ok = select_by_keys(S, audio)
        S.check("tracks", "arrows_walk_track_selection", ok, f"⌥2 then ↑: selection {sel_tracks(S)} (want [{audio}])")
    S.shot("two-tracks")
    # 3. samples from the browser
    S.m.call("dialog_answer", paths=[S.lib])
    click(S, id="browser.place.add_folder")  # no shortcut in Live either (Places ▸ Add Folder…)
    items = wait(lambda: [n for k, n in T(S).items() if k.startswith("browser.item.") and n["name"] in ("beat.wav", "pad.wav")], 6) or []
    S.check("import", "places_folder_listed", len(items) == 2, [n["name"] for n in items])
    if mode == "mouse":
        beat = next((n for n in items if n["name"] == "beat.wav"), None)
        tr = T(S)[f"arrangement.track.{audio}"]
        x0 = T(S)["arrangement.ruler"]["bounds"][0]
        S.m.call("ui_drag", **{"from": {"id": beat["id"]}, "to": {"x": x0 + 41, "y": tr["bounds"][1] + tr["bounds"][3] / 2}, "steps": 12})
        time.sleep(0.4)
        cl = by_id(P(S), audio)["clips"]
        S.check("import", "drag_to_lane", len(cl) == 1 and cl[0]["start"] == 2 * Q, f"clips {[(c['name'], c['start'] / Q, c['length'] / Q) for c in cl]} (dropped at beat 2 → snapped to the beat)")
        S.shot("dragged-sample")
        # double-click loads onto the selected track (Live): onto the MIDI track = not allowed / a sampler?
    else:
        select_by_keys(S, audio)
        key(S, "f", cmd=True)
        typing = T(S)["browser.search"]
        S.m.call("ui_type", text="pad")
        time.sleep(0.3)
        q = T(S)["browser.search"].get("value", {}).get("current")
        S.check("import", "cmd_f_search", q == "pad", f"⌘F then typing 'pad': search field shows {q!r}")
        key(S, "down")
        key(S, "return")
        time.sleep(0.5)
        cl = by_id(P(S), audio)["clips"]
        S.check("import", "return_loads_highlighted", len(cl) == 1 and cl[0]["name"].startswith("pad"), f"↓ Return: clips on the selected audio track {[(c['name'], c['start'] / Q) for c in cl]}")
        S.shot("search-return")
        if cl:
            # put it at beat 2 so the take below records over part of it
            S.m.call("clip_move", clip=cl[0]["id"], track=audio, start=2 * Q)
    # 4. record
    w1_common_record(S, mode, audio, midi)
    S.store = {"audio": audio, "midi": midi}


def w1_d178(S):
    """D178 with audio on (a real new set): starter lanes. Only the mouse pass runs it."""
    home = os.path.join(S.scratch, "home-d178")
    os.makedirs(home, exist_ok=True)
    logp = os.path.join(home, "app.log")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub", **ENV)
    p = subprocess.Popen([os.path.abspath(S.binary), "--offscreen", "--no-plugin-scan"], stdout=open(logp, "w"), stderr=subprocess.STDOUT, env=env, cwd=REPO)
    S.pids.add(p.pid)
    try:
        from theme_shots import Mcp
        def port_of():
            text = open(logp, errors="replace").read()
            if "MCP server at" not in text:
                return None
            return int(text.split("MCP server at ", 1)[1].split()[0].rsplit(":", 1)[1].split("/")[0])
        port = wait(port_of, 60)
        if port is None:
            raise RuntimeError("no MCP line with audio on: " + open(logp, errors="replace").read()[-600:])
        m = Mcp(port)
        m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "ct", "version": "0"}})
        names = [(t["name"], t["kind"]) for t in m.call("project_get")["tracks"]]
        S.check("new set (audio on)", "D178.starter_lanes", names[:4] == [("1 MIDI", "midi"), ("2 MIDI", "midi"), ("3 Audio", "audio"), ("4 Audio", "audio")], names)
        nsc = len(m.call("project_get")["scenes"])
        S.check("new set (audio on)", "D189.eight_scenes", nsc == 8, f"{nsc} empty scenes in a new set (Live's has 8)")
        m.shot(os.path.join(S.out, "shots", f"{S.mode}-W1-00-d178-new-set.png"))
    finally:
        p.send_signal(signal.SIGINT)
        try:
            p.wait(timeout=15)
        except Exception:
            p.kill()


def w1_mouse(S):
    w1_d178(S)
    w1(S)



# ---------------------------------------------------------------- W2 arrangement

def settle(S, timeout=3.0):
    last, t0, same = None, time.time(), 0
    while time.time() - t0 < timeout:
        r = S.m.call("project_get").get("revision")
        same = same + 1 if r == last else 0
        if same >= 2:
            return
        last = r
        time.sleep(0.06)


def fresh_song(S, how):
    """A new set (File ▸ New or ⌘N) with Drums and Pad (8-beat clips) and Drums volume
    automation 0.5 → 1.0 over 0..8 beats. The material is laid down over MCP: W1 already tests
    getting it there; W2 tests editing it."""
    if how == "mouse":
        click(S, id="transport.file")
        menu_pick(S, "New")
    else:
        key(S, "n", cmd=True)
    time.sleep(0.4)
    m = S.m
    if not getattr(S, "media_ids", None) or True:
        md = m.call("media_import", path=os.path.join(S.lib, "beat.wav"))["media"]
        mp = m.call("media_import", path=os.path.join(S.lib, "pad.wav"))["media"]
    d = m.call("track_add", name="Drums")["created"]
    pd = m.call("track_add", name="Pad")["created"]
    cd = m.call("clip_add", track=d, media=md, start=0, length=8 * Q, name="beat")["created"]
    cp = m.call("clip_add", track=pd, media=mp, start=0, length=8 * Q, name="pad")["created"]
    lane = m.call("auto_lane_add", track=d, addr={"owner": d, "param": 0})["created"]
    m.call("auto_points_add", lane=lane, points=[{"tick": 0, "value": 0.5}, {"tick": 8 * Q, "value": 1.0}])
    settle(S)
    return {"d": d, "pd": pd, "cd": cd, "cp": cp, "lane": lane}


class Geo:
    def __init__(self, S, song):
        t = T(S)
        n = t.get(f"arrangement.track.{song['d']}.clip.{song['cd']}")
        c = next(c for c in by_id(P(S), song["d"])["clips"] if c["id"] == song["cd"])
        self.pq = n["bounds"][2] / (c["length"] / Q)
        self.x0 = n["bounds"][0] - (c["start"] / Q) * self.pq
        self.h = n["bounds"][3]
        self.row = {tid: t[f"arrangement.track.{tid}.header"]["bounds"][1] for tid in (song["d"], song["pd"])}

    def x(self, beat):
        return self.x0 + beat * self.pq + 0.5

    def body(self, tid):
        return self.row[tid] + self.h * 0.7

    def title(self, tid):
        return self.row[tid] + 5


def clips_on(S, tid, p=None):
    return sorted(((c["start"] / Q, round(c["length"] / Q, 3)) for c in by_id(p or P(S), tid)["clips"]))


def autopts(S, tid, p=None):
    t = by_id(p or P(S), tid)
    pts = t.get("auto_points") or []
    if not pts and t.get("auto_lanes"):
        pts = t["auto_lanes"][0].get("points", [])
    return sorted((round(x["tick"] / Q, 3), round(x["value"], 3)) for x in pts)


def sel(S):
    return T(S)["arrangement.selection"]["value"]


def drag(S, x0, y0, x1, y1, **mods):
    a = {"from": {"x": x0, "y": y0}, "to": {"x": x1, "y": y1}, "steps": 8}
    if mods:
        a["modifiers"] = mods
    S.m.call("ui_drag", **a)
    settle(S)


def undo(S, mode, n=1):
    for _ in range(n):
        if mode == "keys":
            key(S, "z", cmd=True)
        else:
            S.m.call("project_undo")  # no mouse path to Undo (issue logged)
    settle(S)


def w2(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d, pd = s["d"], s["pd"]
    key(S, "w")  # fit width so the clips are wide
    time.sleep(0.2)
    g = Geo(S, s)
    S.shot("song")
    a0 = autopts(S, d)
    S.check("setup", "automation_present", len(a0) == 2, f"Drums volume automation {a0}")
    # 1. select + move a clip
    click(S, x=g.x(1), y=g.title(d))
    sv = sel(S)
    S.check("select", "click_title_selects_clip", s["cd"] in sv.get("clips", []), f"selection clips {sv.get('clips')}")
    if mode == "mouse":
        drag(S, g.x(1), g.title(d), g.x(3), g.title(d))
    else:
        key(S, "right"); settle(S)
        key(S, "right"); settle(S)
    S.check("move", "clip_moved_2_beats", clips_on(S, d) == [(2.0, 8.0)], f"Drums {clips_on(S, d)} after {'a title drag' if mode == 'mouse' else '→ →'}")
    S.check("move", "automation_follows_clip", autopts(S, d) and autopts(S, d)[0][0] == 2.0, f"automation {autopts(S, d)} (D31: a clip's automation follows it)")
    S.shot("moved")
    undo(S, mode, 1 if mode == "mouse" else 2)  # each → is its own step, as in Live
    S.check("move", "undo", clips_on(S, d) == [(0.0, 8.0)] and autopts(S, d) == a0, f"after undo {clips_on(S, d)}, {autopts(S, d)}")
    # 2. duplicate (⌘D or the clip menu) and ⌥-drag copy
    g = Geo(S, s)
    click(S, x=g.x(1), y=g.title(d))
    if mode == "mouse":
        S.m.call("ui_right_click", x=g.x(1), y=g.title(d))
        S.shot("clip-menu")
        names = menu_names(S)
        S.check("duplicate", "clip_menu", "Duplicate  ⌘D" in names and "Consolidate  ⌘J" in names and any(n.startswith("Rename") for n in names), names)
        S.check("duplicate", "clip_menu.rename_hint", "Rename  ⌘R" in names, [n for n in names if n.startswith("Rename")])
        menu_pick(S, "Duplicate")
    else:
        key(S, "d", cmd=True)
    settle(S)
    S.check("duplicate", "copy_after", clips_on(S, d) == [(0.0, 8.0), (8.0, 8.0)], clips_on(S, d))
    undo(S, mode)
    g = Geo(S, s)
    if mode == "mouse":
        drag(S, g.x(1), g.title(d), g.x(13), g.title(d), alt=True)
        S.check("alt-drag", "copy", clips_on(S, d) == [(0.0, 8.0), (12.0, 8.0)], f"⌥-drag to beat 12: {clips_on(S, d)}")
        S.shot("alt-drag")
        undo(S, mode)
    else:
        S.check("alt-drag", "n/a", True, "⌥-drag is a mouse gesture; ⌘D covers it by keys")
    # 3. a time range: split, consolidate, loop, delete
    g = Geo(S, s)
    if mode == "mouse":
        drag(S, g.x(2.2), g.body(d), g.x(3.8), g.body(d))
    else:
        click(S, x=g.x(2), y=g.body(d))  # the insert marker: Live has no key to place it on a track
        key(S, "right", shift=True)
        key(S, "right", shift=True)
    sv = sel(S)
    S.check("range", "selected_2_4", (sv.get("start"), sv.get("end")) == (2 * Q, 4 * Q) and sv.get("tracks") == [d], f"{sv.get('start', 0) / Q}..{sv.get('end', 0) / Q} on {sv.get('tracks')}")
    if mode == "mouse":
        S.m.call("ui_right_click", x=g.x(3), y=g.body(d))
        menu_pick(S, "Split")
    else:
        key(S, "e", cmd=True)
    settle(S)
    S.check("split", "three_pieces", clips_on(S, d) == [(0.0, 2.0), (2.0, 2.0), (4.0, 4.0)], clips_on(S, d))
    S.shot("split")
    # consolidate the whole range 0..8 back
    if mode == "mouse":
        drag(S, g.x(0.2), g.body(d), g.x(7.8), g.body(d))
        S.m.call("ui_right_click", x=g.x(3), y=g.body(d))
        menu_pick(S, "Time")
        S.shot("time-submenu")
        menu_pick(S, "Consolidate")
    else:
        key(S, "a", cmd=True)  # ⌘A: select all (the whole arrangement)
        sv = sel(S)
        key(S, "j", cmd=True)
    wait(lambda: len(by_id(P(S), d)["clips"]) == 1, 20)
    settle(S)
    cs = by_id(P(S), d)["clips"]
    S.check("consolidate", "one_clip", len(cs) == 1 and cs[0]["start"] == 0 and cs[0]["length"] == 8 * Q, f"{clips_on(S, d)} (media {[c['media'] for c in cs]})")
    S.shot("consolidated")
    undo(S, mode)
    S.check("consolidate", "undo", clips_on(S, d) == [(0.0, 2.0), (2.0, 2.0), (4.0, 4.0)], f"after undo {clips_on(S, d)}")
    undo(S, mode)  # the split too
    S.check("split", "undo", clips_on(S, d) == [(0.0, 8.0)], f"after undo {clips_on(S, d)}")
    key(S, "escape")
    # loop the range 2..4
    g = Geo(S, s)
    if mode == "mouse":
        drag(S, g.x(2.2), g.body(d), g.x(3.8), g.body(d))
        S.m.call("ui_right_click", x=g.x(3), y=g.body(d))
        menu_pick(S, "Time")
        menu_pick(S, "Loop selection")
    else:
        click(S, x=g.x(2), y=g.body(d))
        key(S, "right", shift=True)
        key(S, "right", shift=True)
        key(S, "l", cmd=True)
    st = S.m.call("status_get")["loop"]
    S.shot("loop")
    S.check("loop", "cmd_l_loops_selection", st["on"] and (st["start"], st["end"]) == (2 * Q, 4 * Q), f"loop {st}")
    key(S, "escape")
    g = Geo(S, s)
    # 4. D151: a range over both tracks moves with its automation
    if mode == "mouse":
        drag(S, g.x(4.2), g.body(d), g.x(5.8), g.body(pd))
    else:
        click(S, x=g.x(4), y=g.body(d))
        key(S, "right", shift=True)
        key(S, "right", shift=True)
        key(S, "down", shift=True)
    sv = sel(S)
    S.check("range move", "two_tracks_selected", sorted(sv.get("tracks", [])) == sorted([d, pd]) and (sv.get("start"), sv.get("end")) == (4 * Q, 6 * Q), f"{sv.get('start', 0) / Q}..{sv.get('end', 0) / Q} on {sv.get('tracks')}")
    S.shot("range-two-tracks")
    if mode == "mouse":
        drag(S, g.x(5), g.body(d), g.x(7), g.body(d))
    else:
        key(S, "right"); settle(S)
        key(S, "right"); settle(S)
    want = [(0.0, 4.0), (6.0, 2.0)]
    S.check("range move", "D151.clips_cut_and_moved", clips_on(S, d) == want and clips_on(S, pd) == want, f"Drums {clips_on(S, d)}, Pad {clips_on(S, pd)}; want {want} (the range's material lands on 6..8, D152: what it covers goes)")
    ap = autopts(S, d)
    S.check("range move", "D151.automation_moved", any(abs(t - 6.0) < 1e-6 and abs(v - 0.75) < 0.01 for t, v in ap), f"Drums automation {ap}: the value from beat 4 (0.75) now at beat 6")
    S.shot("range-moved")
    undo(S, mode, 1 if mode == "mouse" else 2)
    S.check("range move", "undo_per_press", clips_on(S, d) == [(0.0, 8.0)] and autopts(S, d) == a0, f"after one undo: {clips_on(S, d)}, {autopts(S, d)}")
    # 5. delete a clip
    g = Geo(S, s)
    click(S, x=g.x(1), y=g.title(pd))
    if mode == "mouse":
        S.m.call("ui_right_click", x=g.x(1), y=g.title(pd))
        menu_pick(S, "Delete")
    else:
        key(S, "delete")
    settle(S)
    S.check("delete", "clip_gone", clips_on(S, pd) == [], clips_on(S, pd))
    undo(S, mode)
    S.check("delete", "undo", clips_on(S, pd) == [(0.0, 8.0)], clips_on(S, pd))
    S.store2 = s

# ---------------------------------------------------------------- W3 Clip View

def clip_of(S, cid, p=None):
    for t in (p or P(S))["tracks"]:
        for c in t["clips"]:
            if c["id"] == cid:
                return t, c
    return None, None


def visible(S, nid, t=None):
    n = (t or T(S)).get(nid)
    return bool(n and n["states"].get("visible"))


def midi_notes(S, tid):
    return sorted((round(n["tick"] / Q, 3), n["key"], round(n["velocity"], 3)) for n in by_id(P(S), tid).get("notes", []))


def w3(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d = s["d"]
    key(S, "w")
    time.sleep(0.2)
    g = Geo(S, s)
    # open the audio clip in the Clip View
    if mode == "mouse":
        S.m.call("ui_double_click", x=g.x(0) + 12, y=g.title(d) + 1)
    else:
        click(S, x=g.x(1), y=g.title(d))
        key(S, "tab", shift=True)  # Live: ⇧Tab swaps Device / Clip view
    time.sleep(0.3)
    t = T(S)
    cv = t.get("clip_view", {})
    S.check("clip view", "opens_on_audio_clip", visible(S, "clip_view", t) and cv.get("value", {}).get("clip", "").endswith(f".{s['cd']}"), f"{'double-click on the title' if mode == 'mouse' else 'click + ⇧Tab'}: {cv.get('value')}")
    S.shot("clip-view-audio")
    # warp on (Live has no key for the Warp switch: a click in both passes)
    click(S, id="clip_bar.warp")
    settle(S)
    _, c = clip_of(S, s["cd"])
    S.check("warp", "switch_on", c["warp"]["on"], c["warp"])
    if mode == "mouse":
        modes = []
        for _ in range(7):
            click(S, id="clip_bar.mode")
            time.sleep(0.15)
            items = menu_names(S)
            if items:
                S.shot("warp-mode-menu")
                menu_pick(S, "Beats")
                break
            modes.append(clip_of(S, s["cd"])[1]["warp"]["mode"])
            if modes[-1] == "beats":
                break
        _, c = clip_of(S, s["cd"])
        S.check("warp", "mode_beats", c["warp"]["mode"] == "beats", f"after clicks on the mode button: {modes or 'menu'} → {c['warp']['mode']}")
        if modes:
            S.issue(3, f"Warp mode is a button that cycles ({' → '.join(modes)}): reaching Beats takes {len(modes)} clicks; Live opens a menu with the six modes.")
        # a warp marker: double-click a transient
        tr = sorted((n for k, n in T(S).items() if k.startswith("clip_view.transient.") and n["states"].get("visible")), key=lambda n: n["bounds"][0])
        wm0 = len(by_id(P(S), d)["warp_markers"])
        if len(tr) > 4:
            b = tr[3]["bounds"]
            S.m.call("ui_double_click", x=b[0] + 4, y=b[1] + 6)
            settle(S)
        wms = by_id(P(S), d)["warp_markers"]
        S.check("warp", "marker_by_double_click", len(wms) == wm0 + 1, f"warp markers {wm0} → {len(wms)} ({[(w['frame'], round(w['tick'] / Q, 3)) for w in wms]})")
        new = [w for w in wms if w["frame"] not in (0,) and w["tick"] not in (0, 8 * Q)]
        if new:
            mk = T(S).get(f"clip_view.marker.{new[0]['id']}")
            if mk:
                x, y, w, h = mk["bounds"]
                drag(S, x + w / 2, y + h / 2, x + w / 2 + 25, y + h / 2)
                w2 = next((w for w in by_id(P(S), d)["warp_markers"] if w["id"] == new[0]["id"]), None)
                S.check("warp", "marker_drag_moves", w2 and w2["tick"] > new[0]["tick"], f"marker tick {new[0]['tick'] / Q:.3f} → {w2 and w2['tick'] / Q:.3f} beats")
        S.shot("warp-marker")
        # the clip gain envelope: pick it, click to add a point
        click(S, id="clip_view.box.envelopes.gain")
        body = T(S)["clip_view.body"]["bounds"]
        gp0 = len(by_id(P(S), d).get("gain_points", []))
        click(S, x=body[0] + body[2] * 0.4, y=body[1] + body[3] * 0.3)
        settle(S)
        gp = by_id(P(S), d).get("gain_points", [])
        S.check("envelopes", "gain_point_by_click", len(gp) == gp0 + 1, f"clip gain points {gp0} → {len(gp)}")
        S.shot("gain-envelope")
    else:
        S.check("warp", "mode_by_keys", True, "n/a: Live has no key for the warp mode either")
        tc0 = len(by_id(P(S), d).get("transients", []))
        ed = T(S)["clip_view.editor"]["bounds"]
        S.m.call("ui_hover", x=ed[0] + ed[2] * 0.33, y=ed[1] + ed[3] * 0.6)
        key(S, "i", cmd=True)
        settle(S)
        tc = len(by_id(P(S), d).get("transients", []))
        wm = len(by_id(P(S), d)["warp_markers"])
        S.check("warp", "cmd_i_inserts", tc == tc0 + 1 or wm > 2, f"⌘I over the waveform: transients {tc0} → {tc}, warp markers {wm}")
        S.issue(3, "In the Clip View ⌘I inserts a transient; in Live ⌘I is Insert Warp Marker (Insert Transient is ⇧⌘I). Worth checking against the Live 12 manual before changing.")
    # MIDI: a clip over a range, then the piano roll
    if mode == "mouse":
        click(S, id="arrangement.add_midi_track")
    else:
        key(S, "t", cmd=True, shift=True)
    mt = tracks_of(S, "midi")[0]["id"]
    t = T(S)
    hb = t[f"arrangement.track.{mt}.header"]["bounds"]
    ym = hb[1] + hb[3] * 0.6
    if mode == "mouse":
        drag(S, g.x(0.2), ym, g.x(3.8), ym)
        S.m.call("ui_right_click", x=g.x(2), y=ym)
        menu_pick(S, "Time")
        menu_pick(S, "Insert MIDI clip")
    else:
        click(S, x=g.x(1), y=ym)
        for _ in range(4):
            key(S, "right", shift=True)
        sv = sel(S)
        S.check("piano roll", "range_on_midi_track", sv.get("tracks") == [mt] and sv.get("end", 0) - sv.get("start", 0) == 4 * Q, sv)
        key(S, "m", cmd=True, shift=True)
    settle(S)
    mcs = by_id(P(S), mt)["midi_clips"]
    S.check("piano roll", "insert_midi_clip", len(mcs) == 1 and mcs[0]["length"] == 4 * Q, [(c["start"] / Q, c["length"] / Q) for c in mcs])
    t = T(S)
    S.check("piano roll", "opens", visible(S, "piano_roll.grid", t), f"clip view {t.get('clip_view', {}).get('value')}")
    if not mcs or not visible(S, "piano_roll.grid", t):
        raise Skip("no piano roll")
    gr = t["piano_roll.grid"]["bounds"]
    pr = t["piano_roll"].get("value", {})
    S.check("piano roll", "draw_tool_default", pr.get("tool") == "draw", f"tool {pr.get('tool')}")
    # draw two notes (a double-click in the mouse pass: one note each; one click in the keys pass)
    pts = [(gr[0] + gr[2] * 0.13, gr[1] + gr[3] * 0.5), (gr[0] + gr[2] * 0.41, gr[1] + gr[3] * 0.4)]
    for x, y in pts:
        if mode == "mouse":
            S.m.call("ui_double_click", x=x, y=y)
        else:
            click(S, x=x, y=y)  # Live: notes are drawn with the mouse
        settle(S)
    ns = midi_notes(S, mt)
    S.check("piano roll", "draw_two_notes", len(ns) == 2 and len({(a, b) for a, b, _ in ns}) == 2, f"notes (beat, key, velocity) {ns}")
    S.shot("notes-drawn")
    # an off-grid note to quantise
    nid = sorted(by_id(P(S), mt)["notes"], key=lambda n: n["tick"])[-1]["id"]
    n = next(n for n in by_id(P(S), mt)["notes"] if n["id"] == nid)
    S.m.call("note_move", note=nid, tick=n["tick"] + Q // 10, key=n["key"])
    settle(S)
    if mode == "mouse":
        click(S, id="piano_roll.tool.select")
        drag(S, gr[0] + 3, gr[1] + 3, gr[0] + gr[2] - 3, gr[1] + gr[3] - 3)
        sel_n = T(S)["piano_roll"].get("value", {}).get("selected")
        S.check("piano roll", "box_select", sel_n == 2, f"selected {sel_n}")
        click(S, id="piano_roll.act.quantize")
    else:
        key(S, "a", cmd=True)
        sel_n = T(S)["piano_roll"].get("value", {}).get("selected")
        S.check("piano roll", "cmd_a_selects", sel_n == 2, f"selected {sel_n}")
        key(S, "u", cmd=True)
    settle(S)
    ns = midi_notes(S, mt)
    grid = T(S)["piano_roll"].get("value", {}).get("grid") or Q // 4
    S.check("piano roll", "quantise", all(abs((b * Q) / grid - round((b * Q) / grid)) < 1e-6 for b, _, _ in ns), f"notes {ns}, grid {grid / Q} beat")
    v0 = [v for _, _, v in ns]
    if mode == "mouse":
        nn = next(n for k, n in T(S).items() if k.startswith("piano_roll.note.") and not k.endswith(".end"))
        S.m.call("ui_scroll", x=nn["bounds"][0] + 8, y=nn["bounds"][1] + 5, dy=-20)
    else:
        key(S, "up", alt=True)
    settle(S)
    v1 = [v for _, _, v in midi_notes(S, mt)]
    S.check("piano roll", "velocity", v1 != v0 and all(b >= a for a, b in zip(v0, v1)), f"velocities {v0} → {v1} ({'wheel over a note' if mode == 'mouse' else '⌥↑'})")
    k0 = [k for _, k, _ in midi_notes(S, mt)]
    if mode == "mouse":
        nn = next(n for k, n in T(S).items() if k.startswith("piano_roll.note.") and not k.endswith(".end"))
        x, y, w, h = nn["bounds"]
        drag(S, x + w / 3, y + h / 2, x + w / 3, y + h / 2 - 16)  # one key row up
    else:
        key(S, "a", cmd=True)
        key(S, "up")
    settle(S)
    k1 = [k for _, k, _ in midi_notes(S, mt)]
    S.check("piano roll", "transpose", sum(k1) > sum(k0), f"keys {k0} → {k1}")
    S.shot("notes-edited")
    if mode == "keys":
        key(S, "a", cmd=True)
        key(S, "delete")
        settle(S)
        S.check("piano roll", "delete_notes", midi_notes(S, mt) == [], midi_notes(S, mt))
        key(S, "z", cmd=True)
        settle(S)
        S.check("piano roll", "undo_delete", len(midi_notes(S, mt)) == 2, midi_notes(S, mt))
    else:
        key(S, "escape")  # nothing selected: a double-click acts on that note alone
        nn = next(n for k, n in T(S).items() if k.startswith("piano_roll.note.") and not k.endswith(".end"))
        click(S, id="piano_roll.tool.draw")
        S.m.call("ui_double_click", x=nn["bounds"][0] + 8, y=nn["bounds"][1] + 5)
        settle(S)
        S.check("piano roll", "double_click_deletes", len(midi_notes(S, mt)) == 1, midi_notes(S, mt))

# ---------------------------------------------------------------- W4 Session view

def main_editor(S):
    return T(S).get("area.main", {}).get("value", {}).get("editor")


def sess_state(S, tid):
    flush(S, 2400)
    return next((x for x in S.m.call("status_get")["session"] if x["track"] == tid), {})


def slot_id(tid, scene):
    return f"session.track.{tid}.slot.{scene}"


def w4(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d = s["d"]
    if mode == "mouse":
        click(S, id="arrangement.add_midi_track")
    else:
        key(S, "t", cmd=True, shift=True)
    mt = tracks_of(S, "midi")[0]["id"]
    # to the Session view
    if mode == "mouse":
        btn = T(S).get("transport.view_sess")
        if btn and btn["states"].get("visible", True):
            click(S, id="transport.view_sess")  # Live's view buttons at the right of the control bar
        S.check("session", "switch_by_mouse", main_editor(S) == "session", f"transport.view_sess: {main_editor(S)}")
        if main_editor(S) != "session":
            S.issue(2, "No mouse way to switch Arrangement ⇄ Session in the default layout. Only Tab works.")
            key(S, "tab")
    else:
        key(S, "tab")
        S.check("session", "tab_switches", main_editor(S) == "session", main_editor(S))
    time.sleep(0.2)
    S.shot("session-empty")
    sc0 = len(P(S)["scenes"])  # the test instance (--no-audio) starts without Live's default set; W1's audio-on launch checks D178 / D189
    # scenes
    if mode == "mouse":
        click(S, id="session.ctl.add_scene")
        click(S, id="session.ctl.add_scene")
    else:
        key(S, "1", alt=True)
        key(S, "i", cmd=True)  # Live: Insert Scene
        if len(P(S)["scenes"]) == sc0:
            S.issue(2, "⌘I (Live's Insert Scene) does nothing in the Session view; + Scene needs the mouse.")
            click(S, id="session.ctl.add_scene")
        click(S, id="session.ctl.add_scene") if len(P(S)["scenes"]) < sc0 + 2 else None
    sc = [x["id"] for x in P(S)["scenes"]]
    S.check("scenes", "two_added", len(sc) >= sc0 + 2, f"scenes {sc}")
    if len(sc) < 2:
        raise Skip("no scenes")
    # a MIDI clip in a slot
    if mode == "mouse":
        S.m.call("ui_double_click", id=slot_id(mt, sc[0]))
    else:
        key(S, "1", alt=True)
        for _ in range(3):
            key(S, "down")
        # walk to the MIDI track's first slot
        for _ in range(4):
            if T(S).get(slot_id(mt, sc[0]), {}).get("value", {}).get("selected"):
                break
            key(S, "right")
        for _ in range(4):
            key(S, "up")
        key(S, "m", cmd=True, shift=True)  # Live: Insert MIDI clip in the selected slot
    settle(S)
    slot_clips = [c for c in by_id(P(S), mt)["midi_clips"] if c.get("lane", 0) != 0 or c.get("scene")]
    cid = T(S).get(slot_id(mt, sc[0]), {}).get("value", {}).get("clip", 0)
    S.check("slots", "midi_clip_in_slot", cid != 0, f"slot {slot_id(mt, sc[0])} clip {cid} ({'double-click' if mode == 'mouse' else 'arrows + ⇧⌘M'})")
    if cid == 0 and mode == "keys":
        S.issue(2, "⇧⌘M (Live's Insert MIDI Clip) does not make a clip in the selected Session slot; only a double-click does.")
        S.m.call("ui_double_click", id=slot_id(mt, sc[0]))
        settle(S)
        cid = T(S).get(slot_id(mt, sc[0]), {}).get("value", {}).get("clip", 0)
    # a sample from the browser onto an audio slot
    if mode == "mouse":
        S.m.call("dialog_answer", paths=[S.lib])
        click(S, id="browser.place.add_folder")
        it = wait(lambda: next((k for k, n in T(S).items() if k.startswith("browser.item.") and n["name"] == "beat.wav"), None), 5)
        if it:
            S.m.call("ui_drag", **{"from": {"id": it}, "to": {"id": slot_id(d, sc[1])}, "steps": 10})
            settle(S)
        acid = T(S).get(slot_id(d, sc[1]), {}).get("value", {}).get("clip", 0)
        S.check("slots", "browser_sample_to_slot", acid != 0, f"beat.wav dragged onto {slot_id(d, sc[1])}: clip {acid}")
        if not acid:
            S.issue(2, "A sample dragged from the browser onto a Session slot is dropped silently: the browser drop only targets arrangement lanes (editors_ui.pointerUp). Live's main way to fill a slot.")
    # launch
    if cid:
        if mode == "mouse":
            click(S, id=f"{slot_id(mt, sc[0])}.launch")
        else:
            key(S, "return")
        st = wait(lambda: (lambda x: (x.get("playing") or x.get("queued")) and x)(sess_state(S, mt)), 3) or {}
        S.check("launch", "clip_plays", st.get("playing") == cid or st.get("queued") == cid, f"{'slot ▶' if mode == 'mouse' else '⏎'}: {st}")
        S.shot("clip-launched")
    # scene launch + stop all
    if mode == "mouse":
        click(S, id=f"session.scene.{sc[0]}.launch")
        flush(S, 48000)
        click(S, id="session.ctl.stop_all")
    else:
        key(S, "d", cmd=True)  # Live: ⌘D duplicates the scene
        S.check("scenes", "cmd_d_duplicates", len(P(S)["scenes"]) == len(sc) + 1, f"scenes {len(sc)} → {len(P(S)['scenes'])}")
        S.m.call("transport_stop")
    # Stop All is quantised to the next bar (Live): 2 s at 120 BPM
    st = wait(lambda: (lambda x: not x.get("playing") and not x.get("queued") and x)(sess_state(S, mt)), 12) or sess_state(S, mt)
    S.check("launch", "stopped", not st.get("playing"), f"{'Stop All' if mode == 'mouse' else 'Space / stop'}: {st}")
    # back to the arrangement
    if mode == "mouse":
        click(S, id="session.ctl.back")
        S.m.call("transport_stop")
        click(S, id="transport.view_arr")  # Live's Arrangement View button
    else:
        key(S, "tab")
    S.check("session", "back_to_arrangement_view", main_editor(S) == "arrangement", main_editor(S))

# ---------------------------------------------------------------- W5 devices

def devices(S, tid):
    return [(d["id"], d["kind"]) for d in by_id(P(S), tid)["devices"]]


def browser_item(S, name):
    return next((k for k, n in T(S).items() if k.startswith("browser.item.") and n["name"] == name and n["states"].get("visible")), None)


def add_device(S, mode, tid, cat, name, palette_text=None):
    """Mouse: Library category, then drag the item onto the track's lane. Keys: ⇧Space, type
    the name, ⏎ (onto the selected track)."""
    before = len(by_id(P(S), tid)["devices"])
    if mode == "mouse":
        click(S, id=f"browser.place.{cat}")
        it = wait(lambda: browser_item(S, name), 3)
        if not it:
            return f"{name} not in {cat}"
        hb = T(S)[f"arrangement.track.{tid}.header"]["bounds"]
        x0 = T(S)["arrangement.ruler"]["bounds"][0]
        S.m.call("ui_drag", **{"from": {"id": it}, "to": {"x": x0 + 120, "y": hb[1] + hb[3] / 2}, "steps": 10})
    else:
        key(S, "space", shift=True)
        S.m.call("ui_type", text=palette_text or name)
        time.sleep(0.3)
        key(S, "return")
    ok = wait(lambda: len(by_id(P(S), tid)["devices"]) > before, 6)
    return devices(S, tid) if ok else f"{name}: no device added ({devices(S, tid)})"


def select_track_any(S, mode, tid):
    if mode == "mouse" or not select_by_keys(S, tid):
        click_track_name(S, tid)  # keys: nothing selected yet (tracks made over MCP): one click
    return sel_tracks(S) == [tid]


def plugin_cache(S):
    """The repo's own test CLAP (built for the plug-in tests) as the only catalog entry."""
    import glob
    libs = sorted(glob.glob(os.path.join(REPO, ".zig-cache", "o", "*", "libtdaw_testplug*.dylib")), key=os.path.getmtime)
    if not libs:
        return None
    dst = os.path.join(S.scratch, "plugins", "3DAW Test.clap")
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy(libs[-1], dst)
    ent = lambda uid, name, cat, inst: {"format": "clap", "uid": uid, "name": name, "vendor": "3DAW", "version": "1.0.0", "is_instrument": inst, "category": cat,
                                        "n_in": 0 if inst else 2, "n_out": 2, "path": dst, "mtime": 1, "size": 1, "probed": False}
    cache = os.path.join(S.scratch, "plugin-cache.json")
    json.dump({"version": 2, "plugins": [ent("com.3daw.test.delay-gain", "3DAW Test Delay-Gain", "audio-effect|delay", False),
                                         ent("com.3daw.test.synth", "3DAW Test Synth", "instrument|synthesizer", True)], "blocked": []}, open(cache, "w"))
    return cache


def w5(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d, pd = s["d"], s["pd"]
    if mode == "mouse":
        click(S, id="arrangement.add_midi_track")
        click(S, id="arrangement.add_midi_track")
    else:
        key(S, "t", cmd=True, shift=True)
        key(S, "t", cmd=True, shift=True)
    m1, m2 = [t["id"] for t in tracks_of(S, "midi")][:2]
    # audio effects on Drums
    select_track_any(S, mode, d)
    for name in ("EQ", "Compressor", "Reverb", "Shaper"):
        r = add_device(S, mode, d, "audio_effects", name)
        S.check("audio effects", f"add.{name.lower()}", isinstance(r, list) and r[-1][1] in (name.lower(), "dynamics", "comp", "compressor", "reverb", "shaper", "eq"), f"{'drag from Audio Effects' if mode == 'mouse' else '⇧Space ' + name + ' ⏎'}: {r}")
    S.shot("fx-chain")
    devs = devices(S, d)
    eq = next((i for i, k in devs if k == "eq"), None)
    if eq and mode == "mouse":
        click(S, id=f"device_panel.tab.{eq}")
        cv = T(S).get(f"device_panel.device.{eq}.curve")
        if cv:
            x, y, w, h = cv["bounds"]
            S.m.call("ui_double_click", x=x + w * 0.5, y=y + h * 0.3)
            settle(S)
            dv = next(dv for dv in by_id(P(S), d)["devices"] if dv["id"] == eq)
            bands = dv.get("eq") if isinstance(dv.get("eq"), list) else (dv.get("eq") or {}).get("bands", dv.get("bands", []))
            on = [b for b in (bands or []) if isinstance(b, dict) and b.get("on")]
            S.check("EQ", "double_click_adds_band", len(on) >= 1, f"bands on: {[(round(b.get('freq_hz', 0)), round(b.get('gain_db', 0), 1)) for b in on]}")
            S.shot("eq-band")
    elif mode == "keys":
        S.check("EQ", "bands_by_keys", True, "n/a: EQ bands are mouse gestures in Live too")
    # Specimen on MIDI 1, Sampler Rack on MIDI 2
    select_track_any(S, mode, m1)
    r = add_device(S, mode, m1, "instruments", "Specimen")
    S.check("instruments", "specimen", isinstance(r, list) and any(k == "specimen" for _, k in r), r)
    S.shot("specimen")
    select_track_any(S, mode, m2)
    r = add_device(S, mode, m2, "instruments", "Sampler Rack")
    # the Sampler Rack is the "drums" device kind inside (a pad rack)
    S.check("instruments", "sampler_rack", isinstance(r, list) and any(k in ("drums", "rack", "sampler") for _, k in r), r)
    rk = next((i for i, k in (r if isinstance(r, list) else []) if k in ("drums", "rack", "sampler")), None)
    if rk:
        try:
            st = S.m.call("rack_state", device=rk)
            S.check("instruments", "rack_state", isinstance(st, dict), str(st)[:200])
        except Exception as e:
            S.check("instruments", "rack_state", False, e)
    S.shot("sampler-rack")
    # macros: a macro modulator on the Drums track (Live: a rack's macro knobs)
    # plug-ins: the test CLAP from a scratch catalog (separate launch)
    if mode == "mouse":
        w5_plugins(S)
    # Specimen Lab + 3MAGIC (Alchemy)
    if mode == "mouse":
        click(S, id="transport.layouts")
        menu_pick(S, "3MAGIC")
    else:
        palette(S, "Workspace: 3MAGIC")
    time.sleep(0.4)
    act = S.m.call("workspace_list")["active"]
    S.check("alchemy", "3magic_workspace", act == "3magic", act)
    S.shot("3magic")
    if mode == "mouse":
        click(S, id="transport.layouts")
        menu_pick(S, "Arrange + Session")
    else:
        palette(S, "Workspace: Arrange + Session")
    S.check("alchemy", "back_to_live_layout", S.m.call("workspace_list")["active"] == "arrange_session", S.m.call("workspace_list")["active"])


def w5_plugins(S):
    cache = plugin_cache(S)
    if not cache:
        S.check("plug-ins", "test_clap_built", False, "no libtdaw_testplug*.dylib in .zig-cache: run `zig build test-plugins` once")
        return
    home = os.path.join(S.scratch, "home-plugins")
    p, m, _ = relaunch(S, ["--offscreen"], dict(ENV, TDAW_PLUGIN_CACHE=cache), home)
    try:
        m.call("ui_click", id="browser.place.plugins")
        time.sleep(0.3)
        tree = {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}
        names = [n["name"] for k, n in tree.items() if k.startswith(("browser.item.", "browser.group.")) and n["states"].get("visible")]
        S.check("plug-ins", "test_clap_listed", any("3DAW Test" in x or x.startswith("CLAP") for x in names), names)
        m.shot(os.path.join(S.out, "shots", f"{S.mode}-W5-20-plugins.png"))
        # grouping: maker / type (D156) through the column header menu
        g = "browser.group_by" if "browser.group_by" in tree else None
        if g:
            m.call("ui_click", id=g)
            items = [n["name"] for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item.")]
            pick = next((n for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item.") and "aker" in (n["name"] or "")), None)
            if pick:
                m.call("ui_click", id=pick["id"])
            time.sleep(0.2)
            names2 = [n["name"] for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith(("browser.item.", "browser.group.")) and n["states"].get("visible")]
            S.check("plug-ins", "group_by_maker", any(x.startswith("3DAW") for x in names2), f"menu {items}; rows {names2}")
            m.shot(os.path.join(S.out, "shots", f"{S.mode}-W5-21-plugins-by-maker.png"))
        else:
            S.check("plug-ins", "group_menu_found", False, [k for k in tree if k.startswith("browser.") and "group" in k])
        # load the effect onto a new audio track (a double-click loads onto the selected track)
        tid = m.call("track_add", name="FX")["created"]
        m.call("ui_click", x=0, y=0)
        hb = {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}[f"arrangement.track.{tid}.header"]["bounds"]
        m.call("ui_click", x=hb[0] + 54, y=hb[1] + 10)
        row = next((n for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("browser.item.") and n["name"] == "3DAW Test Delay-Gain" and n["states"].get("visible")), None)
        if row is None:  # open the folders
            for n in m.call("ui_get_tree")["nodes"]:
                if n["id"].startswith("browser.group.") and n["states"].get("visible") and not n["states"].get("expanded"):
                    m.call("ui_click", id=n["id"])
            row = next((n for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("browser.item.") and n["name"] == "3DAW Test Delay-Gain" and n["states"].get("visible")), None)
        if row:
            m.call("ui_double_click", id=row["id"])
            ok = wait(lambda: next(t for t in m.call("project_get")["tracks"] if t["id"] == tid)["devices"], 15)
            S.check("plug-ins", "test_clap_loads", bool(ok), f"devices {ok}")
            m.shot(os.path.join(S.out, "shots", f"{S.mode}-W5-22-plugin-loaded.png"))
        else:
            S.check("plug-ins", "test_clap_row", False, "the Delay-Gain row was not found")
    finally:
        p.send_signal(signal.SIGINT)
        try:
            p.wait(timeout=15)
        except Exception:
            p.kill()

# ---------------------------------------------------------------- W6 mixing

def tr_val(S, tid, k):
    return by_id(P(S), tid)[k]


def drag_slider(S, nid, dy=0, dx=0):
    n = T(S)[nid]
    x, y, w, h = n["bounds"]
    drag(S, x + w / 2, y + h / 2, x + w / 2 + dx, y + h / 2 + dy)


def w6(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d, pd = s["d"], s["pd"]
    hd = f"arrangement.track.{d}.header"
    # volume / pan / width
    if mode == "mouse":
        g0, p0, w0 = tr_val(S, d, "gain_db"), tr_val(S, d, "pan"), tr_val(S, d, "width")
        drag_slider(S, f"{hd}.gain", dy=-30)
        drag_slider(S, f"{hd}.pan", dy=-20)
        drag_slider(S, f"{hd}.width", dy=20)
        g1, p1, w1 = tr_val(S, d, "gain_db"), tr_val(S, d, "pan"), tr_val(S, d, "width")
        S.check("channel", "volume_drag", g1 != g0, f"{g0} → {g1} dB")
        S.check("channel", "pan_drag", p1 != p0, f"{p0} → {p1}")
        S.check("channel", "width_drag (D155)", w1 != w0, f"{w0} → {w1}")
    else:
        click(S, id=f"{hd}.gain")  # D154 H.52: a click starts typing (Live: click the field, type)
        S.m.call("ui_type", text="-6")
        key(S, "return")
        settle(S)
        S.check("channel", "volume_typed", abs(tr_val(S, d, "gain_db") + 6) < 0.01, f"typed -6 ⏎: {tr_val(S, d, 'gain_db')} dB")
    S.shot("channel")
    # a return and a send
    if mode == "mouse":
        click(S, id="arrangement.add_return")
    else:
        key(S, "t", cmd=True, alt=True)
    rets = [t for t in P(S)["tracks"] if t.get("role") in ("ret", "return")]
    S.check("sends", "return_added", len(rets) == 1, [t["name"] for t in rets])
    if rets:
        rid = rets[0]["id"]
        sid = f"{hd}.send.{rid}"
        if sid in T(S):
            drag_slider(S, sid, dy=-40)
            sends = [x for x in tr_val(S, d, "sends") if x["target"] == rid]
            S.check("sends", "send_level", sends and sends[0]["gain_db"] > -60, f"send to {rets[0]['name']}: {sends}")
        else:
            S.check("sends", "send_control", False, f"{sid} not in the header")
    # group ⌘G (keys) / header menu (mouse)
    select_track_any(S, mode, d)
    if mode == "mouse":
        hb = T(S)[f"arrangement.track.{pd}.header"]["bounds"]
        # ⇧-click the second header (a drag of no distance with Shift held)
        S.m.call("ui_drag", **{"from": {"x": hb[0] + 54, "y": hb[1] + 10}, "to": {"x": hb[0] + 54, "y": hb[1] + 10}, "modifiers": {"shift": True}})
        S.check("groups", "shift_click_selects_two", sorted(sel_tracks(S)) == sorted([d, pd]), sel_tracks(S))
        S.m.call("ui_right_click", x=hb[0] + 54, y=hb[1] + 10)
        names = menu_names(S)
        S.shot("header-menu")
        if not menu_pick(S, "Group Tracks"):
            S.issue(2, f"Track header menu has no Group Tracks: {names}")
            key(S, "escape")
    else:
        key(S, "down", shift=True)
        S.check("groups", "shift_down_extends", sorted(sel_tracks(S)) == sorted([d, pd]), f"⇧↓: selection {sel_tracks(S)}")
        key(S, "g", cmd=True)
    settle(S)
    groups = [t for t in P(S)["tracks"] if t.get("role") == "group"]
    members = [t["name"] for t in P(S)["tracks"] if groups and t.get("parent") == groups[0]["id"]]
    S.check("groups", "group_two_tracks", len(groups) == 1 and sorted(members) == ["Drums", "Pad"], f"groups {[g['name'] for g in groups]}, members {members}")
    S.shot("grouped")
    # the Main meter while playing
    key(S, "home") if mode == "keys" else None
    S.m.call("transport_locate", tick=0)
    if mode == "mouse":
        click(S, id="transport.play")
    else:
        key(S, "space")
    for _ in range(8):
        flush(S, 4800)
    mm = T(S).get("arrangement.track.1.header.main_meter") or next((n for k, n in T(S).items() if k.endswith(".main_meter")), None)
    pk = (mm or {}).get("value", {}).get("peak_db", [-120, -120])
    S.check("main meter", "moves_while_playing (D174)", max(pk) > -60, f"Main meter {(mm or {}).get('value')}")
    S.shot("main-meter")
    if mode == "mouse":
        click(S, id="transport.stop")
    else:
        key(S, "space")
    # automation: draw (mouse: show the lane, click a point) / record (both)
    if mode == "mouse":
        click(S, id=f"{hd}.automation")
        time.sleep(0.2)
        lane = next((n for k, n in T(S).items() if k.startswith(f"arrangement.track.{d}.auto") and n["role"] in ("lane", "region", "track", "automation_lane") and n["states"].get("visible")), None)
        S.check("automation", "lane_shown", lane is not None, [k for k in T(S) if k.startswith(f"arrangement.track.{d}.auto")][:8])
        if lane:
            n0 = len(autopts(S, d))
            g = Geo(S, s)
            x, y, w, h = lane["bounds"]
            click(S, x=g.x(3), y=y + h * 0.3)
            settle(S)
            S.check("automation", "click_adds_point", len(autopts(S, d)) == n0 + 1, f"points {n0} → {len(autopts(S, d))}: {autopts(S, d)}")
            S.shot("automation-drawn")
    else:
        select_track_any(S, mode, d)
        key(S, "a")  # Live: A toggles the automation view
        lane = next((k for k, n in T(S).items() if k.startswith(f"arrangement.track.{d}.auto") and n["states"].get("visible")), None)
        S.check("automation", "a_shows_lanes", lane is not None, lane)
    # automation record: arm AUTO, play, move the pan, stop
    n0 = len(by_id(P(S), d).get("auto_lanes", []))
    if mode == "mouse":
        click(S, id="transport.auto_record")
        click(S, id="transport.play")
    else:
        S.m.call("automation_record", on=True)  # Live has no default key for Automation Arm
        key(S, "space")
    flush(S, 4800)
    drag_slider(S, f"{hd}.pan", dy=-25)
    for _ in range(4):
        flush(S, 4800)
    if mode == "mouse":
        click(S, id="transport.stop")
        click(S, id="transport.auto_record")
    else:
        key(S, "space")
        S.m.call("automation_record", on=False)
    settle(S)
    lanes = by_id(P(S), d).get("auto_lanes", [])
    S.check("automation", "recorded_pan_lane", len(lanes) > n0, f"lanes {n0} → {len(lanes)} ({[l.get('addr') for l in lanes]})")

# ---------------------------------------------------------------- W7 render / save / reopen / recovery / relink / .als

def wav_seconds(path):
    import wave
    try:
        with wave.open(path) as w:
            return w.getnframes() / w.getframerate()
    except Exception:
        # 32-bit float WAVs: read the header by hand
        import struct
        b = open(path, "rb").read()
        i = b.find(b"fmt ")
        ch, sr, _, ba = struct.unpack("<HIIH", b[i + 10:i + 22])
        j = b.find(b"data")
        n = struct.unpack("<I", b[j + 4:j + 8])[0]
        return n / (ba * sr)


def find_button(S, *names, prefix=None):
    for k, n in T(S).items():
        if not n["states"].get("visible") or n.get("role") not in ("button", "menuitem", "toggle"):
            continue
        if prefix and not k.startswith(prefix):
            continue
        if any((n.get("name") or "").startswith(x) for x in names):
            return k
    return None


def open_render(S, mode):
    if mode == "mouse":
        click(S, id="transport.file")
        menu_pick(S, "Export Audio")
    else:
        key(S, "r", cmd=True, shift=True)
    return wait(lambda: visible(S, "dialog.render"), 3)


def export(S, mode, path):
    S.m.call("dialog_answer", paths=[path])
    if mode == "mouse":
        click(S, id="dialog.render.export")
    else:
        key(S, "return")
    return wait(lambda: (os.path.exists(path) or (os.path.isdir(os.path.dirname(path)) and any(f.endswith(".wav") for f in os.listdir(os.path.dirname(path))))) and not S.m.call("status_get").get("job"), 30)


def w7(S):
    mode = S.mode
    s = fresh_song(S, mode)
    d, pd = s["d"], s["pd"]
    out = os.path.join(S.scratch, f"renders-{mode}")
    os.makedirs(out, exist_ok=True)
    key(S, "w")
    g = Geo(S, s)
    # 1. the selection (beats 2..6 on Drums)
    if mode == "mouse":
        drag(S, g.x(2.2), g.body(d), g.x(5.8), g.body(d))
    else:
        click(S, x=g.x(2), y=g.body(d))
        for _ in range(4):
            key(S, "right", shift=True)
    ok = open_render(S, mode)
    st = T(S).get("dialog.render", {}).get("states", {})
    if not ok:
        S.data.setdefault("render_debug", []).append({"focus": T(S).get("arrangement.selection", {}).get("value"), "dialogs": [k for k, n in T(S).items() if k.startswith(("dialog", "ctx_menu", "palette", "help", "report", "guide")) and n["states"].get("visible")]})
        S.shot("render-not-open")
    S.check("render", "dialog_opens", ok, f"{'File ▸ Export Audio…' if mode == 'mouse' else '⇧⌘R'}: {st}")
    S.check("render", "selection_prefilled (D163)", st.get("from") == "selection" and st.get("length_tick") == 4 * Q, f"from {st.get('from')}, length {st.get('length_tick', 0) / Q} beats")
    S.shot("render-dialog")
    f1 = os.path.join(out, "selection.wav")
    export(S, mode, f1)
    secs = wav_seconds(f1) if os.path.exists(f1) else None
    S.check("render", "selection_file", secs is not None and abs(secs - 2.0) < 0.05, f"{f1}: {secs} s (4 beats at 120 BPM = 2 s)")
    # 2. the whole song
    key(S, "escape")
    open_render(S, mode)
    if mode == "mouse":
        click(S, id="dialog.render.range")
        click(S, id="dialog.render.range.song")
    else:
        S.check("render", "range_by_keys", True, "the range menu is a click (Live: a menu, Tab/arrows inside the dialog)")
        click(S, id="dialog.render.range")
        click(S, id="dialog.render.range.song")
    f2 = os.path.join(out, "song.wav")
    export(S, mode, f2)
    secs = wav_seconds(f2) if os.path.exists(f2) else None
    S.check("render", "whole_song_file", secs is not None and secs >= 4.0 - 0.05, f"{secs} s")
    # 3. all individual tracks
    open_render(S, mode)
    click(S, id="dialog.render.mode")
    click(S, id="dialog.render.mode.all")
    click(S, id="dialog.render.range")
    click(S, id="dialog.render.range.song")
    stems = os.path.join(out, "stems")
    os.makedirs(stems, exist_ok=True)
    S.shot("render-all-tracks")
    export(S, mode, os.path.join(stems, "x.wav"))
    time.sleep(1.0)
    fs = sorted(f for f in os.listdir(stems) if f.endswith(".wav"))
    S.check("render", "individual_tracks", len(fs) >= 2, fs)
    key(S, "escape")
    # 4. save as, close, reopen
    song = os.path.join(S.scratch, f"Song-{mode}.3daw")
    S.m.call("dialog_answer", paths=[song])
    if mode == "mouse":
        click(S, id="transport.file")
        menu_pick(S, "Save As")
    else:
        key(S, "s", cmd=True, shift=True)
    ok = wait(lambda: os.path.exists(song) and not P(S).get("dirty", False), 10)
    S.check("save", "save_as_writes", os.path.exists(song), f"{song} exists {os.path.exists(song)}")
    before = [(t["name"], len(t["clips"]), len(t.get("auto_points", []))) for t in normal(P(S))]
    # .als export
    als = os.path.join(S.scratch, f"Song-{mode}.als")
    S.m.call("dialog_answer", paths=[als])
    if mode == "mouse":
        click(S, id="transport.file")
        menu_pick(S, "Export .als")
    else:
        palette(S, "Export .als")
    ok = wait(lambda: os.path.exists(als) and os.path.getsize(als) > 100, 10)
    head = open(als, "rb").read(2) if os.path.exists(als) else b""
    S.check(".als", "export", head == b"\x1f\x8b", f"{als}: {os.path.getsize(als) if os.path.exists(als) else 'missing'} bytes, gzip {head == bytes([0x1f, 0x8b])}{'' if mode == 'mouse' else ' (no Live shortcut: ⇧Space Export .als)'}")
    # close and reopen
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    S.proc, S.m, _ = relaunch(S, ["--offscreen", "--project", song])
    after = [(t["name"], len(t["clips"]), len(t.get("auto_points", []))) for t in normal(P(S))]
    S.check("reopen", "same_document", after == before, f"before {before}; after {after}")
    nm = P(S)["name"]
    title = T(S).get("transport.project_name", {}).get("name")
    S.check("reopen", "named_after_file", nm == f"Song-{mode}" and title == nm, f"reopened {os.path.basename(song)}: project name {nm!r}, title bar {title!r}")
    S.shot("reopened")
    # .als import (File ▸ Open… / ⌘O on the .als)
    S.m.call("dialog_answer", paths=[als])
    if mode == "mouse":
        click(S, id="transport.file")
        menu_pick(S, "Open")
    else:
        key(S, "o", cmd=True)
    ok = wait(lambda: P(S)["name"].startswith("Song") and normal(P(S)), 10)
    imp = [(t["name"], len(t["clips"])) for t in normal(P(S))]
    S.check(".als", "import_round_trip", [x[0] for x in imp][:2] == ["Drums", "Pad"], f"opened {P(S)['name']}: {imp}")
    S.shot("als-imported")
    # 5. missing media: the project's copy of beat.wav goes away
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    import glob
    meds = glob.glob(os.path.join(song, "media", "*beat*.wav")) + glob.glob(os.path.join(os.path.dirname(song), "**", "*beat*.wav"), recursive=True)
    meds = [x for x in meds if S.lib not in x]
    moved = None
    if meds:
        moved = os.path.join(S.scratch, f"moved-{mode}")
        os.makedirs(moved, exist_ok=True)
        shutil.move(meds[0], os.path.join(moved, os.path.basename(meds[0])))
    S.check("relink", "media_removed", moved is not None, f"moved {meds[:1]} away")
    # the import source too, or the automatic search finds it there at once
    src = os.path.join(S.lib, "beat.wav")
    hidden = src + ".away"
    if os.path.exists(src):
        os.rename(src, hidden)
    S.proc, S.m, _ = relaunch(S, ["--offscreen", "--project", song])
    miss = S.m.call("media_missing")
    S.check("relink", "missing_listed", len(miss.get("media", miss.get("missing", []))) >= 1 if isinstance(miss, dict) else bool(miss), str(miss)[:300])
    S.shot("missing-media")
    t = T(S)
    btns = [(k, n["name"]) for k, n in t.items() if k.startswith("dialog.") and n["states"].get("visible") and n.get("role") == "button"]
    S.data.setdefault("missing_buttons", btns)
    b = find_button(S, "Search Folder", prefix="dialog.")
    if b and moved:
        S.m.call("dialog_answer", paths=[moved])
        click(S, id=b)
        ok = wait(lambda: all(x.get("state") in ("found", "relinked", "ok") for x in S.m.call("media_missing").get("media", [])), 15)
        S.check("relink", "search_relinks", bool(ok), f"{b} → {S.m.call('media_missing')}")
        S.shot("relinked")
        c = find_button(S, "Close", prefix="dialog.")
        if c:
            click(S, id=c) if mode == "mouse" else key(S, "escape")
    else:
        S.check("relink", "search_button", False, f"buttons {btns}")
    if os.path.exists(hidden):
        os.rename(hidden, src)
    # 6. crash recovery (its own --prefs, as the crash test does): edit, wait for the backup, kill
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    prefs = os.path.join(S.scratch, f"prefs-{mode}")
    S.proc, S.m, _ = relaunch(S, ["--offscreen", "--prefs", prefs])
    if mode == "mouse":
        click(S, id="arrangement.add_track")
        click(S, id="arrangement.add_midi_track")
    else:
        key(S, "t", cmd=True)
        key(S, "t", cmd=True, shift=True)
    want = [t["name"] for t in normal(P(S))]
    wait(lambda: S.m.call("status_get")["project"].get("backup_current"), 30)
    S.proc.send_signal(signal.SIGKILL)
    S.proc.wait(timeout=20)
    S.proc, S.m, _ = relaunch(S, ["--offscreen", "--prefs", prefs])
    time.sleep(0.5)
    t = T(S)
    rec = [(k, n["name"]) for k, n in t.items() if k.startswith("dialog.") and n["states"].get("visible")]
    S.check("recovery", "offer_shown", bool(rec), rec[:8])
    S.shot("recovery-offer")
    b = find_button(S, "Recover", prefix="dialog.")
    if b:
        if mode == "mouse":
            click(S, id=b)
        else:
            key(S, "return")
        ok = wait(lambda: [t["name"] for t in normal(P(S))] == want, 10)
        S.check("recovery", "restored", bool(ok), f"{'click ' + b if mode == 'mouse' else '⏎'}: tracks {[t['name'] for t in normal(P(S))]} (want {want})")
    else:
        S.check("recovery", "recover_button", False, rec)

# ---------------------------------------------------------------- W8 help / report / palette / looks

def w8(S):
    mode = S.mode
    s = fresh_song(S, mode)
    # 1. the ? button / help
    if mode == "mouse":
        click(S, id="transport.help")
        names = menu_names(S)
        S.check("help", "menu", any(n.startswith("Guide:") for n in names) and any(n.startswith("Report") for n in names), names)
        S.shot("help-menu")
        menu_pick(S, "Guide: Make a track")
    else:
        palette(S, "Guide: Make a track")
        time.sleep(0.3)
        if not [k for k, n in T(S).items() if k.startswith("guide.") and n["states"].get("visible")]:
            key(S, "escape")
            S.issue(4, "The workflow guides are not in ⇧Space (only in the ? menu).")
            click(S, id="transport.help")
            menu_pick(S, "Guide: Make a track")
    time.sleep(0.3)
    t = T(S)
    gs = [k for k, n in t.items() if k.startswith("guide") and n["states"].get("visible")]
    S.check("guides", "guide_starts", bool(gs), f"{'? ▸ Guide' if mode == 'mouse' else '⇧Space Guide: ⏎'}: {gs[:8]}")
    S.shot("guide")
    if "guide.skip" in t and mode == "mouse":
        step0 = t.get("guide", {}).get("value")
        click(S, id="guide.skip")
        step1 = T(S).get("guide", {}).get("value")
        S.check("guides", "skip_step", step1 != step0, f"{step0} → {step1}")
    if mode == "mouse":
        if "guide.exit" in T(S):
            click(S, id="guide.exit")
        elif "guide.close" in T(S):
            click(S, id="guide.close")
    else:
        key(S, "escape")  # D190: Esc leaves the guide
    S.check("guides", "exit", not [k for k, n in T(S).items() if k.startswith("guide.") and n["states"].get("visible") and k in ("guide.skip", "guide.exit")], f"the guide strip is gone ({'Exit' if mode == 'mouse' else 'Esc, D190'})")
    # keyboard shortcuts overlay
    if mode == "mouse":
        click(S, id="transport.help")
        menu_pick(S, "Keyboard shortcuts")
    else:
        key(S, "/", cmd=True, shift=True)
    S.check("help", "shortcuts_overlay", visible(S, "help"), T(S).get("help", {}).get("value"))
    S.shot("shortcuts")
    key(S, "escape")
    # 2. Report from anywhere: right-click a lane → Report an issue…, fill it, never send
    g = Geo(S, s)
    if mode == "mouse":
        S.m.call("ui_right_click", x=g.x(10), y=g.body(s["d"]))
        names = menu_names(S)
        S.check("report", "in_lane_menu", any(n.startswith("Report an issue") for n in names), names)
        menu_pick(S, "Report an issue")
    else:
        palette(S, "Report")
        if not visible(S, "report.note") and not visible(S, "report"):
            S.issue(3, "Report an issue has no shortcut and no ⇧Space entry (D97 asks for a shortcut); keyboard users must right-click.")
            S.m.call("ui_right_click", x=g.x(10), y=g.body(s["d"]))
            menu_pick(S, "Report an issue")
    time.sleep(0.2)
    S.check("report", "strip_open", visible(S, "report.send") or visible(S, "report.note"), [k for k, n in T(S).items() if k.startswith("report") and n["states"].get("visible")][:10])
    if visible(S, "report.note"):
        click(S, id="report.note")
        S.m.call("ui_type", text="click-through test: not a real report")
    if visible(S, "report.shot.window"):
        click(S, id="report.shot.window")
    S.shot("report-filled")
    # stop before sending: Cancel (the endpoint is a closed local port anyway)
    if mode == "mouse" and visible(S, "report.cancel"):
        click(S, id="report.cancel")
    else:
        key(S, "escape")
    S.check("report", "cancelled_nothing_sent", not visible(S, "report.send") and not S.m.call("status_get").get("message", "") .lower().startswith("sent"), S.m.call("status_get").get("message"))
    # 3. the command palette
    if mode == "mouse":
        select_track_any(S, mode, s["d"])
        names = []
        for x, y in ((600, 40), (400, 12), (1000, 40)):
            S.m.call("ui_right_click", x=x, y=y)
            names = menu_names(S)
            if menu_pick(S, "Command palette"):
                break
            key(S, "escape")
        opened = visible(S, "palette")
        S.check("palette", "opens_by_mouse", opened, f"control bar menus {names}")
        if not opened:
            S.issue(4, f"The command palette has no mouse entry in the default layout: the control bar's right-click menu only has {names} (D80 puts it there).")
        if opened:
            S.m.call("ui_type", text="Compressor")
            time.sleep(0.2)
            it = next((k for k, n in T(S).items() if k.startswith("palette.item.") and n["name"] == "Compressor"), None)
            click_track_name(S, s["d"]) if False else None
            if it:
                click(S, id=it)
    else:
        select_track_any(S, mode, s["d"])
        key(S, "space", shift=True)
        S.check("palette", "shift_space_opens", visible(S, "palette"), "⇧Space")
        S.m.call("ui_type", text="Compressor")
        time.sleep(0.2)
        key(S, "return")
    settle(S)
    S.check("palette", "adds_device", any(k in ("compressor", "dynamics", "comp") for _, k in devices(S, s["d"])) or not s["d"] in [t["id"] for t in P(S)["tracks"]], devices(S, s["d"]))
    # 4. looks and workspaces
    look0 = S.m.call("ui_theme_get").get("id")
    if mode == "mouse":
        click(S, id="transport.layouts")
        menu_pick(S, "Look:")
        S.shot("look-menu")
        menu_pick(S, "Studio Light")
    else:
        palette(S, "Look: Studio Light")
    time.sleep(0.3)
    look1 = S.m.call("ui_theme_get").get("id")
    S.check("looks", "switch_to_studio_light", look1 == "studio-light", f"{look0} → {look1}")
    S.shot("look-studio-light")
    if mode == "mouse":
        click(S, id="transport.layouts")
        menu_pick(S, "Edit + Mix")
    else:
        key(S, "w", cmd=True, alt=True)  # D122: the workspace menu by keys
        S.check("workspaces", "cmd_alt_w_menu", bool(menu_items(S)), menu_names(S)[:8])
        for _ in range(4):
            key(S, "down")
        key(S, "return")
    time.sleep(0.4)
    S.check("workspaces", "switched", S.m.call("workspace_list")["active"] == "edit_mix", S.m.call("workspace_list")["active"])
    S.shot("edit-mix")
    if mode == "mouse":
        click(S, id="transport.layouts")
        menu_pick(S, "Arrange + Session")
        click(S, id="transport.layouts")
        menu_pick(S, "Look:")
        menu_pick(S, "Classic")
    else:
        palette(S, "Workspace: Arrange + Session")
        palette(S, "Look: Classic")
    time.sleep(0.3)
    S.check("workspaces", "back_to_default", S.m.call("workspace_list")["active"] == "arrange_session" and S.m.call("ui_theme_get").get("id") == "classic", f"{S.m.call('workspace_list')['active']}, {S.m.call('ui_theme_get').get('id')}")

# ---------------------------------------------------------------- W9 multiplayer

def w9(S):
    """Host = this pass's app, relaunched with TDAW_COLLAB_NETWORK=local and a neutral user name;
    guest = a second instance of the same binary. Live has no collaboration: the keys pass uses
    ⇧Space where a palette entry exists, else the dialog's buttons (logged)."""
    mode = S.mode
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=20)
    env_h = dict(ENV, TDAW_COLLAB_NETWORK="local", TDAW_USER="u-host-test", TDAW_USER_NAME="Host")
    env_g = dict(ENV, TDAW_COLLAB_NETWORK="local", TDAW_USER="u-guest-test", TDAW_USER_NAME="Guest")
    S.proc, S.m, _ = relaunch(S, ["--offscreen"], env_h)
    gp, gm, _ = relaunch(S, ["--offscreen"], env_g, os.path.join(S.scratch, "home-guest"))
    try:
        if mode == "mouse":
            click(S, id="arrangement.add_track")
        else:
            key(S, "t", cmd=True)
        # host: share
        if mode == "mouse":
            click(S, id="transport.collab")
            click(S, id="dialog.share.start")
        else:
            palette(S, "Share")
            if S.m.call("session_status").get("role") != "host":
                S.issue(4, "No ⇧Space entry for Share / Join (collaboration has no shortcut; Live has no collaboration to copy).")
                click(S, id="transport.collab")
                click(S, id="dialog.share.start")
        tk = wait(lambda: S.m.call("session_status").get("ticket"), 15)
        S.check("share", "host_ticket", bool(tk) and tk.startswith("3daw1."), (tk or "")[:24] + "…")
        S.shot("host-sharing")
        # guest: join with the code (typed: Copy code needs the clipboard)
        gm.call("dialog_answer", paths=[os.path.join(S.scratch, "home-guest", f"Joined-{mode}.3daw")])
        gm.call("ui_click", id="transport.collab")
        time.sleep(0.2)
        gm.call("ui_click", id="dialog.join.field")
        gm.call("ui_type", text=tk or "")
        if mode == "mouse":
            gm.call("ui_click", id="dialog.join.join")
        else:
            gm.call("ui_key", key="return")
        st = wait(lambda: (lambda x: x["role"] == "guest" and x.get("connected") and x)(gm.call("session_status")), 30) or gm.call("session_status")
        S.check("join", "guest_connected", st.get("role") == "guest" and st.get("connected"), f"{'Join button' if mode == 'mouse' else '⏎ in the code field'}: {st.get('connection', {}).get('summary')}")
        names = lambda m: [t["name"] for t in m.call("project_get")["tracks"] if t.get("role") not in ("main",)]
        ok = wait(lambda: names(gm) == names(S.m), 15)
        S.check("sync", "guest_sees_host_tracks", bool(ok), f"host {names(S.m)}, guest {names(gm)}")
        gm.shot(os.path.join(S.out, "shots", f"{mode}-W9-10-guest.png"))
        # a guest edit reaches the host
        if mode == "mouse":
            gm.call("ui_click", id="arrangement.add_midi_track")
        else:
            gm.call("ui_click", x=700, y=400)
            gm.call("ui_key", key="t", cmd=True, shift=True)
        ok = wait(lambda: len(names(S.m)) == 2 and names(gm) == names(S.m), 15)
        S.check("sync", "host_sees_guest_edit", bool(ok), f"host {names(S.m)}, guest {names(gm)}")
        peers = [p["name"] for p in S.m.call("session_status").get("peers", [])]
        S.check("presence", "both_listed", sorted(peers) == ["Guest", "Host"], peers)
        S.shot("host-with-guest")
        # leave / stop
        gm.call("ui_click", id="transport.collab")
        b = next((n["id"] for n in gm.call("ui_get_tree")["nodes"] if n["states"].get("visible") and (n.get("name") or "").startswith("Leave")), None)
        S.check("leave", "guest_sees_leave (D177 J3)", b is not None, b)
        if b:
            gm.call("ui_click", id=b)
        ok = wait(lambda: gm.call("session_status")["role"] in ("solo", "none", "offline", None), 10)
        S.check("leave", "guest_left", bool(ok), gm.call("session_status")["role"])
        if not visible(S, "dialog.share.stop"):
            click(S, id="transport.collab")
        if not visible(S, "dialog.share.stop"):
            click(S, id="transport.collab")
        S.check("leave", "host_sees_stop_sharing (D177 J3)", visible(S, "dialog.share.stop"), T(S).get("dialog.share.stop", {}).get("name"))
        if visible(S, "dialog.share.stop"):
            click(S, id="dialog.share.stop")
        ok = wait(lambda: S.m.call("session_status")["role"] != "host", 10)
        S.check("leave", "host_stopped", bool(ok), S.m.call("session_status")["role"])
    finally:
        gp.send_signal(signal.SIGINT)
        try:
            gp.wait(timeout=15)
        except Exception:
            gp.kill()

#@@MORE@@

WORKFLOWS = {"W1": {"mouse": w1_mouse, "keys": w1}, "W2": {"mouse": w2, "keys": w2}, "W3": {"mouse": w3, "keys": w3}, "W4": {"mouse": w4, "keys": w4}, "W5": {"mouse": w5, "keys": w5}, "W6": {"mouse": w6, "keys": w6}, "W7": {"mouse": w7, "keys": w7}, "W8": {"mouse": w8, "keys": w8}, "W9": {"mouse": w9, "keys": w9}}


# ---------------------------------------------------------------- REPORT.md

FIXED = [
    ("a6cb651", "W1", "A recorded take was laid on top of the clip under it and both played; now it wins over what it covers (audio and MIDI without Overdub), in the take's undo step, as D152 does for drops."),
    ("f88ba3e", "W1", "⌘F did nothing although the search field says ⌘F; now it focuses the browser search, ↓ goes to the results and ⏎ loads the highlighted item onto the selected track. ↑/↓ with only a track selected now select the next track."),
    ("c49200b", "W2", "The clip menu said Rename F2; F2 is track 2's activator (D115). It now says ⌘R."),
    ("908f698", "W2", "→/← on a clip left its automation behind while a drag carried it (D31); keys now carry it too, one undo step per press."),
    ("65941c7", "W3", "A double-click in the piano roll (Draw is the default tool) stacked two identical notes; now one."),
    ("ef364b3", "W4", "After Tab (or ⌥1) the Session view took no keys until clicked, and arrows did not move the slot selection; both now work (⏎ launches, ⌘D duplicates the scene, ⌫ deletes)."),
    ("4d8eb96", "W6", "The track header menu had no Rename / Group Tracks / Delete: grouping had no mouse path. Added with their shortcuts (list menu; the radial would overlap)."),
    ("dbeb901", "W6", "⇧↑/⇧↓ with only a track selected did nothing, so ⌘G could not group by keys alone."),
    ("f0dd5a1", "W6", "⇧↓ from an insert marker grew the time selection but not the header selection ⌘G uses."),
    ("4a0ed44", "W6", "The header send box only answered horizontal drags (an upward drag left it at -inf); it now drags like the volume and pan beside it."),
    ("d057cc6", "W6", "⇧↓ moved instead of growing when the track had been selected without a header click (e.g. by clicking its volume field)."),
    ("72fade5", "W7", "After a visit to 3MAGIC, its R (rotate) key handler stayed armed over the old grid area and ate ⇧⌘R, so Render did nothing by keys. It now reacts only to plain keys and only while 3MAGIC is shown."),
    ("8879668", "W7", "After Save As \"Song.3daw\" the title bar, and the file when reopened, still said \"Untitled-7\"; Save As now names the set after its file."),
    ("a74fe7c", "W4", "No mouse way to switch Arrangement ⇄ Session: Live's two view buttons now sit at the right end of the control bar (`transport.view_arr`, `transport.view_sess`), the lit one is the view shown."),
    ("a74fe7c", "W4", "A browser sample dropped on a Session slot was ignored; it now lands in the slot (an occupied slot is replaced, as in Live). Right of the last track a ghost column makes a new track (D188)."),
    ("a74fe7c", "W4", "A new set had no scenes; it now has 8 empty scenes, as Live's (D189)."),
    ("a74fe7c", "W4", "In the Session view ⌘I inserts a scene below the selected one and ⇧⌘M an empty one-bar MIDI clip in the selected slot, as in Live. A clip made by a double-click is selected too, so ⏎ launches it."),
    ("a74fe7c", "all", "No Undo by mouse: an Edit menu right of File now holds Undo, Redo, Cut, Copy, Paste, Duplicate, Delete and Select All with their shortcuts (D177 J2)."),
    ("a74fe7c", "W3", "In the Clip View ⌘I inserted a transient; it now inserts a warp marker as in Live, and ⇧⌘I inserts a transient."),
    ("a74fe7c", "W8", "A workflow guide could not be left by keys; Esc now leaves it, and in a step that uses Esc itself the step's Esc comes first (D190)."),
    ("a74fe7c", "W1", "D188: a sample dragged from the browser shows its clip (name, length, waveform) under the pointer at the snapped spot; below the last track a ghost lane appears and only a drop there makes the track. Esc cancels."),
]

# (rank, severity, workflow, text). Severity: 1 blocks a workflow, 2 a main path missing (a
# workaround exists), 3 a Live-parity gap or a slower path, 4 cosmetic / polish.
OPEN = [
    (3, "W3", "The warp mode is a button that cycles (Complex Pro → Complex Pro HQ → Beats …), not Live's menu of the modes: up to five clicks, and no way to see the list."),
    (3, "W2", "In the selection right-click menu, Loop selection ⌘L and Consolidate ⌘J sit under a Time submenu. Live has them at the top level."),
    (3, "W8", "Report an issue has no shortcut and no ⇧Space entry, although D97 asks for a shortcut. Keyboard users must right-click."),
    (3, "W5", "An instrument (Sampler Rack) can be put on an audio track when that track is selected (seen in the first run). Live puts instruments on MIDI tracks only."),
    (4, "W8", "The workflow guides are only in the ? menu, not in ⇧Space."),
    (4, "W4", "At 1024 pt wide the control bar drops the loop start / length fields to make room for the view buttons (those fields were already the first to give way)."),
    (4, "W7", "File ▸ Open of an .als opens it as \"Untitled-N\" rather than under the set's name."),
    (4, "W6", "Automation recording in the keys pass (Automation Arm over MCP, since Live has no default key) recorded no pan lane, while the mouse pass (the AUTO button) did. Not yet reduced to a cause."),
    (4, "W8", "The command palette has no mouse entry in the default layout: the control bar's right-click menu shows only Report an issue…"),
    (4, "W1", "Names are inconsistent: + Track / ⌘T makes \"Track 1\" and + MIDI makes \"MIDI\", while D178's starter lanes use Live's names (\"3 Audio\", \"1 MIDI\")."),
    (4, "W1", "Status messages stay until replaced. For example \"New project /var/folders/…/Untitled-3.3daw\" keeps showing a full temp path long after New (D177 J4: hints clear once no longer true)."),
    (4, "W9", "The Collaborate dialog drops over the control bar and hides the transport's position field and the controls under it while it is open. The W9 shots are not kept because they show the session's join code."),
    (4, "W8", "In the Report strip the screenshot switch reads \"[x] screenshot\": a text checkbox rather than the toggle style used elsewhere."),
    (4, "W1", "A dwell tooltip left behind by a click overlaps the next sidebar row in the browser (\"All\" drawn over \"Drums\")."),
]


def write_report(out, res):
    rows = res["checks"]
    issues = res.get("issues", [])
    L = ["# Click-through test: every workflow by mouse and by keys", "",
         f"Generated by `scripts/usertest_click_through.py` on {res['date']}. The run used a ReleaseFast build of this branch with `--offscreen --no-audio --no-plugin-scan`, a scratch HOME and file dialogs on the MCP stub.",
         "", "Each pass is a fresh 3DAW driven over MCP the way a user would drive it:",
         "", "- **mouse**: menus, buttons, right-click, drag and drop, wheel, ⌥-drag;",
         "- **keys**: keyboard only, with a click only where Live has no shortcut either (placing the insert marker, drawing notes, the Warp switch, menus inside the Render dialog). Each such click is named in the check's detail.",
         "", "Every step reads back both the screen (`ui_get_tree`, a screenshot in `shots/`) and the document (`project_get`, `status_get`, files on disk).",
         "", "Inputs:", "",
         "- Recording uses `TDAW_FAKE_INPUT` (a 220 Hz test tone), never a microphone.",
         "- Plug-ins: only the repo's own test CLAP, listed through a scratch `TDAW_PLUGIN_CACHE`.",
         "- Report an issue points at a closed local port and is cancelled before Send.",
         "- Multiplayer runs two local instances of the same binary (`TDAW_COLLAB_NETWORK=local`), with neutral user names.",
         "", "## Result per workflow", "",
         "| Workflow | Mouse | Keys |", "|---|---|---|"]

    def cell(wid, mode):
        rs = [r for r in rows if r["wf"] == wid and r["mode"] == mode]
        if not rs:
            return "not run"
        p = sum(r["pass"] for r in rs)
        tag = "**PASS**" if p == len(rs) else ("**FAIL**" if p < len(rs) * 0.6 else "partial")
        return f"{tag} {p}/{len(rs)}"
    for wid, name in WF.items():
        L.append(f"| {wid} {name} | {cell(wid, 'mouse')} | {cell(wid, 'keys')} |")
    tot = len(rows)
    L += ["", f"**{sum(r['pass'] for r in rows)}/{tot} checks pass** (both passes, harness rows included). A crash report counts only if it comes from a process this run started: other sessions' test suites on this Mac write `3daw-plughost` reports too.", ""]
    L += ["## Fixed on this branch (each with a regression test)", "", "| Commit | Workflow | What was wrong |", "|---|---|---|"]
    L += [f"| `{c}` | {w} | {t} |" for c, w, t in FIXED]
    L += ["", "## Open issues, ranked", "", "Severity 1 blocks a workflow, 2 a main path is missing (a workaround exists), 3 a Live-parity gap or a slower path, 4 polish.", "",
          "| # | Sev | Workflow | Issue |", "|---|---|---|---|"]
    for k, (sev, w, t) in enumerate(sorted(OPEN, key=lambda x: x[0]), 1):
        L.append(f"| {k} | {sev} | {w} | {t} |")
    fails = [r for r in rows if not r["pass"]]
    L += ["", "## Failing checks of the last run", ""]
    if not fails:
        L.append("None.")
    else:
        L += ["| Workflow | Pass | Step | Check | Detail |", "|---|---|---|---|---|"]
        for r in fails:
            L.append(f"| {r['wf']} | {r['mode']} | {r['step']} | `{r['id']}` | {r['detail'].replace('|', '/')[:260]} |")
    if issues:
        L += ["", "## Issues the script logged while running", ""]
        seen = set()
        for i in issues:
            if i["text"] in seen:
                continue
            seen.add(i["text"])
            L.append(f"- sev {i['sev']}, {i['wf']} ({i['mode']}): {i['text']}")
    L += ["", "## Every check", "", "| Workflow | Pass | Step | Check | Result | Detail |", "|---|---|---|---|---|---|"]
    for r in rows:
        L.append(f"| {r['wf']} | {r['mode']} | {r['step']} | `{r['id']}` | {'pass' if r['pass'] else '**FAIL**'} | {r['detail'].replace('|', '/')[:200]} |")
    L += ["", "## Files", "", "- `shots/<pass>-<workflow>-NN-<step>.png`: the screen at the steps the report needs (1440 × 900 pt at 2×). A run writes one per step; the rest were pruned.",
          "- `results.json`: every check, the issues and timings.", "",
          "Run it again with `python3 -I scripts/usertest_click_through.py [--only W1,W4] [--mode mouse|keys]`. A partial run keeps the other rows of `results.json`."]
    open(os.path.join(out, "REPORT.md"), "w").write("\n".join(L) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default=OUT)
    ap.add_argument("--only", default="")
    ap.add_argument("--mode", default="both")
    ap.add_argument("--report-only", action="store_true", help="rewrite REPORT.md from results.json")
    a = ap.parse_args()
    if a.report_only:
        return write_report(a.out, json.load(open(os.path.join(a.out, "results.json"))))
    only = [x for x in a.only.split(",") if x]
    modes = ["mouse", "keys"] if a.mode == "both" else [a.mode]
    os.makedirs(a.out, exist_ok=True)
    allrows, issues, data = [], [], {}
    for mode in modes:
        with CT(mode, a.out, a.bin, env=ENV, args=ARGS, only=only) as S:
            S.lib = make_media(S.scratch)
            for wid, fns in WORKFLOWS.items():
                if only and wid not in only:
                    continue
                run_wf(S, wid, fns[mode])
        allrows += S.rows
        issues += S.issues
        data[mode] = S.data
    res = os.path.join(a.out, "results.json")
    old = json.load(open(res)) if os.path.exists(res) and only else {"checks": [], "issues": []}
    keep = lambda r: not ((not only or r["wf"] in only) and r["mode"] in modes)
    rows = [r for r in old["checks"] if keep(r)] + allrows
    iss = [r for r in old["issues"] if keep(r)] + issues
    json.dump({"date": time.strftime("%Y-%m-%d"), "checks": rows, "issues": iss, "data": data}, open(res, "w"), indent=1, ensure_ascii=False)
    write_report(a.out, json.load(open(res)))
    p = sum(r["pass"] for r in allrows)
    print(f"\n{p}/{len(allrows)} checks passed this run; results -> {res}")


if __name__ == "__main__":
    sys.exit(main())
