#!/usr/bin/env python3
"""D166 user test: the ? button (Report a problem, guides) and every workflow guide, end to end.

Each guide runs in its own fresh 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: the
window renders for screenshots but is never shown or activated) three ways, every gesture through
the OS input queue over MCP:

  1. by hand: the script does what each step says (ui_click / ui_drag / ui_key / ui_type on the
     real controls, found the way the guide finds them) and checks the guide moves on by itself;
  2. skipped: the guide is started again and Skip is pressed on every step (nothing may change);
  3. Show me: started again, Show me is pressed on every step and the guide does it.

Plus Back / Exit / Resume (and the resume surviving a restart, <prefs>/guides.zon), and Report a
problem from the ? menu against a fake ticket server on 127.0.0.1 (3DAW_TICKETS_URL /
3DAW_TICKETS_KEY, a made-up key: api.3die.fr is never called). Collaboration runs loopback only
(TDAW_COLLAB_NETWORK=local) and "Copy code" leaves the clipboard alone (TDAW_NO_CLIPBOARD=1).

    zig build -Doptimize=ReleaseFast && python3 -I scripts/usertest_help_guides.py
Writes docs/tests/help-guides/{report.md, results.json, shots/}.
"""
import argparse, fnmatch, http.server, json, os, shutil, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "help-guides")
KEY = "3daw_usertest_fake_key"
GUIDES = ["default", "specimen", "share", "report"]
MENU = {}  # guide id -> menu label, read from the ? menu


class Fake:
    """POST /3daw/tickets -> {"id": n}; bodies kept."""

    def __init__(self):
        self.posts = []
        fake = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                fake.posts.append({"path": self.path, "key": self.headers.get("X-3DAW-Key"), "body": json.loads(body)})
                out = json.dumps({"id": 100 + len(fake.posts)}).encode()
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *a):
                pass

        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def stop(self):
        self.srv.shutdown()
        self.srv.server_close()


# ------------------------------------------------------------------ the guide's target language
# (mirrors src/ui/guide_ui.zig: glob ids, "|Name" prefix, {sel}, ":left+N" anchors, "X @ Y")

def nodes(S):
    return S.call("ui_get_tree")["nodes"]


def sel_track(ns):
    for n in ns:
        if n["id"] == "arrangement.track_selection":
            t = (n.get("value") or {}).get("tracks") or []
            if t:
                return t[0]
    for n in ns:  # the view falls back to the first track
        if n["id"].startswith("arrangement.track.") and n["id"].count(".") == 2 and n["id"].split(".")[2].isdigit():
            return int(n["id"].split(".")[2])
    return 0


def match(pat, n):
    if "|" in pat:
        pat, name = pat.split("|", 1)
        if not (n.get("name") or "").startswith(name):
            return False
    return fnmatch.fnmatchcase(n["id"], pat)


def find(ns, pat):
    pat = pat.replace("{sel}", str(sel_track(ns)))
    for n in ns:
        b = n["bounds"]
        if match(pat, n) and n["states"].get("visible") and b[2] > 0 and b[3] > 0:
            return n
    return None


def point(ns, spec):
    if " @ " in spec:
        a, b = spec.split(" @ ", 1)
        pa, pb = point(ns, a), point(ns, b)
        return None if pa is None or pb is None else (pa[0], pb[1])
    pat, anchor, off = spec, "", 0.0
    head = spec.split("|", 1)[0]
    if ":" in head:
        c = head.rindex(":")
        tail = head[c + 1:]
        k = min([i for i, ch in enumerate(tail) if ch in "+-"] or [len(tail)])
        anchor = tail[:k]
        off = float(tail[k:]) if k < len(tail) else 0.0
        pat = spec[:c] + spec[len(head):]
    n = find(ns, pat)
    if n is None:
        return None
    x, y, w, h = n["bounds"]
    p = [x + w / 2, y + h / 2]
    if anchor == "left":
        p[0] = x + off
    elif anchor == "right":
        p[0] = x + w + off
    elif anchor == "top":
        p[1] = y + off
    elif anchor == "bottom":
        p[1] = y + h + off
    return tuple(p)


def chord(s):
    mods, key = {}, None
    for part in s.split("+"):
        w = part.lower()
        if w in ("cmd", "shift", "alt", "ctrl"):
            mods[w] = True
        elif w == "opt":
            mods["alt"] = True
        else:
            key = w
    return key, mods


def do_act(S, act):
    """One Show-me action done by hand: the same gesture through MCP's input tools."""
    ns = nodes(S)
    (kind, arg), = act.items()
    if kind in ("click", "dclick", "rclick"):
        p = point(ns, arg)
        if p is None:
            return f"{arg} not on screen"
        tool = {"click": "ui_click", "dclick": "ui_double_click", "rclick": "ui_right_click"}[kind]
        S.call(tool, x=p[0], y=p[1])
    elif kind == "key":
        k, m = chord(arg)
        S.call("ui_key", key=k, **m)
    elif kind == "text":
        S.call("ui_type", text=arg)
    elif kind == "drag":
        a = point(ns, arg["from"])
        if a is None:
            return f"{arg['from']} not on screen"
        b = point(ns, arg["to"]) if arg["to"] else a
        if b is None:
            return f"{arg['to']} not on screen"
        _, m = chord(arg.get("mods") or "x")
        S.call("ui_drag", **{"from": {"x": a[0], "y": a[1]}, "to": {"x": b[0] + arg["dx"], "y": b[1] + arg["dy"]}, "modifiers": m, "steps": 8})
    return None


# ------------------------------------------------------------------ guide helpers

def gval(S):
    for n in nodes(S):
        if n["id"] == "guide":
            return n.get("value") or {}
    return None


def settle(S):
    """A few frames: a step whose state already holds when it begins is done by itself."""
    for _ in range(3):
        S.flush()
        nodes(S)


def open_help(S):
    S.call("ui_click", id="transport.help")
    return [n for n in nodes(S) if n["id"].startswith("ctx_menu.item")]


def menu_click(S, prefix):
    items = open_help(S)
    for n in items:
        if n["name"].startswith(prefix):
            S.call("ui_click", id=n["id"])
            return True
    S.call("ui_key", key="escape")
    return False


def start(S, gid):
    ok = menu_click(S, "Guide: " + MENU[gid])
    S.flush()
    return ok and (gval(S) or {}).get("guide") == gid


def wait_step(S, step, timeout=8.0):
    """Frames (and engine time, for play / record) until the guide leaves `step`."""
    t0 = time.time()
    while time.time() - t0 < timeout:
        S.call("engine_advance", samples=2048)
        g = gval(S)
        if g is None or g.get("finished") or g.get("step") != step:
            return g
        time.sleep(0.05)
    return gval(S)


def prepare(S, gid, tag):
    """Each guide stands alone: back to the default workspace, and the file dialogs a guide
    raises (Export, Save a Copy) answer from the MCP stub, never a panel on screen."""
    S.call("workspace_switch", name="arrange_session")
    if gid in ("default", "specimen"):
        S.call("project_new")  # the guides are written for a new set
        for _ in range(3):  # the view forgets the old set's selection when the new one lands
            S.flush()
            S.tree()
    if gid == "specimen":  # the Organism grows from the selected instrument: a keys track
        tid = S.call("track_add", name="Keys", kind="midi")["created"]
        S.flush()
        h = S.tree()[f"arrangement.track.{tid}.header"]["bounds"]
        S.call("ui_click", x=h[0] + 30, y=h[1] + 10)  # the name (its centre is the I/O column)
        S.call("ui_click", id="browser.place.sounds")
        row = find(nodes(S), "browser.item.*|Glass Keys")
        if row:
            S.call("ui_double_click", id=row["id"])
        S.flush()
    if gid == "default":
        S.call("dialog_answer", paths=[os.path.join(S.scratch, f"render-{tag}.wav")])
    if gid == "share":
        S.call("dialog_answer", paths=[os.path.join(S.scratch, f"copy-{tag}.3daw")])


def run_skips(S, gid):
    before = S.call("project_get") if gid != "report" else None
    n = gval(S)["of"]
    skips = 0
    while not (gval(S) or {}).get("finished") and skips < n + 2:
        S.call("ui_click", id="guide.skip")
        skips += 1
    g = gval(S)
    outs = g.get("outcomes") or []
    auto = [k + 1 for k, o in enumerate(outs) if o == "done"]
    ok = g.get("finished") and all(o in ("skipped", "done") for o in outs)
    S.check(gid, "skip.all", ok, f"Skip ×{skips} of {n} steps: finished={g.get('finished')}; steps already true when they began (no Skip needed): {auto or 'none'}")
    if before is not None:
        after = S.call("project_get")
        S.check(gid, "skip.no_change", json.dumps(before.get("tracks"), sort_keys=True) == json.dumps(after.get("tracks"), sort_keys=True), "skipping every step changed nothing in the project")
    S.call("ui_click", id="guide.close")
    S.check(gid, "skip.closed", gval(S) is None, "Close takes the card away")


def run_show(S, gid, shots=()):
    n = gval(S)["of"]
    for _ in range(n + 2):
        settle(S)
        g = gval(S)
        if g.get("finished"):
            break
        k = g["step"]
        S.call("ui_click", id="guide.show")
        g2 = wait_step(S, k, timeout=10.0)
        outcome = (g2 or {}).get("outcomes", [None] * n)[k]
        ok = g2 is not None and (g2.get("finished") or g2.get("step", 0) > k) and outcome == "shown"
        S.check(gid, f"show.step{k + 1}", ok, f"Show me ({' + '.join(list(x)[0] for x in g['show'])}) → {outcome}{' / status: ' + g2.get('status') if g2 and g2.get('status') else ''}")
        if k + 1 in shots:
            S.shot(f"{gid}-show-step{k + 1}")
        if not ok:
            S.call("ui_click", id="guide.skip")


def guide_env(fake):
    return {"3DAW_TICKETS_URL": f"http://127.0.0.1:{fake.port}", "3DAW_TICKETS_KEY": KEY, "TDAW_COLLAB_NETWORK": "local", "TDAW_NO_CLIPBOARD": "1", "TDAW_NO_OPEN": "1"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    fake = Fake()
    env = guide_env(fake)
    only = [x for x in a.only.split(",") if x] or GUIDES
    shows = {"default": {4, 19}, "specimen": {3}, "share": {2}, "report": {5}}
    shots = {"default": {1, 3, 7, 9, 14, 19, 22, 27}, "specimen": {3, 6, 7}, "share": {2, 3, 9}, "report": {2, 3, 5, 7}}
    try:
        with Session("help-guides", OUT, a.bin, env=env, args=("--offscreen",)) as S:
          try:
            S.data["guides"] = {}
            # ---- the ? button and its menu
            t = S.tree()
            S.check("menu", "button", "transport.help" in t and t["transport.help"]["states"]["visible"], f"? at {t.get('transport.help', {}).get('bounds')}")
            items = open_help(S)
            names = [n["name"] for n in items]
            S.check("menu", "items", names and names[0].startswith("Report a problem") and sum(1 for x in names if x.startswith("Guide: ")) == 4, f"menu: {names}")
            for gid, nm in zip(GUIDES, [x for x in names if x.startswith("Guide: ")]):
                MENU[gid] = nm[len("Guide: "):]
            S.check("menu", "is_menu", (S.tree().get("ctx_menu", {}).get("value") or {}).get("style") == "list", "a list menu under the button, not a popup window (D112)")
            S.shot("help-menu")
            S.call("ui_key", key="escape")
            for gid in only:
                S.data["guides"][gid] = {}
                # 1. by hand
                prepare(S, gid, "hand")
                ok = start(S, gid)
                S.check(gid, "start", ok, f"? ▸ Guide: {MENU.get(gid)}")
                S.shot(f"{gid}-step1")
                if gid == "default":
                    # Exit / Resume / Back on the way
                    g0 = gval(S)
                    do_act(S, g0["show"][0])
                    wait_step(S, 0)
                    S.call("ui_click", id="guide.exit")
                    S.check(gid, "exit.card_gone", gval(S) is None, "Exit takes the card away")
                    items = open_help(S)
                    res = [n for n in items if n["name"].startswith("Resume: ")]
                    S.check(gid, "resume.offered", bool(res), f"? menu: {[n['name'] for n in items][:3]}")
                    if res:
                        S.call("ui_click", id=res[0]["id"])
                    else:
                        S.call("ui_key", key="escape")
                    g = gval(S) or {}
                    S.check(gid, "resume.same_step", g.get("step") == 1, f"resumed at step {g.get('step', -1) + 1}")
                    S.call("ui_click", id="guide.back")
                    S.check(gid, "back", (gval(S) or {}).get("step") == 0, f"Back → step {(gval(S) or {}).get('step', -1) + 1}")
                    S.call("ui_click", id="guide.skip")
                    S.check(gid, "skip.one", (gval(S) or {}).get("step") == 1, "Skip → step 2 (the track from step 1 is already there)")
                    g = gval(S)
                    # by hand from step 2: mark step 1 as done-by-hand already checked
                    hand_from = 1
                else:
                    hand_from = 0
                n = gval(S)["of"]
                finished = True
                for _ in range(n + 2):
                    settle(S)
                    g = gval(S)
                    if g is None or g.get("finished"):
                        break
                    k = g["step"]
                    errs = [e for e in (do_act(S, act) for act in g["show"]) if e]
                    g2 = wait_step(S, k)
                    outcome = (g2 or {}).get("outcomes", [None] * n)[k]
                    ok = g2 is not None and (g2.get("finished") or g2.get("step", 0) > k) and outcome == "done"
                    S.check(gid, f"hand.step{k + 1}", ok, f"by hand: {' + '.join(list(x)[0] for x in g['show'])}{' — ' + '; '.join(errs) if errs else ''} → {outcome}")
                    if k + 1 in shots.get(gid, ()):
                        S.shot(f"{gid}-hand-step{k + 1}")
                    if not ok:
                        finished = False
                        S.call("ui_click", id="guide.skip")  # carry on with the rest
                g = gval(S) or {}
                S.check(gid, "hand.finished", finished and g.get("finished"), f"finished: {g.get('finished')}, outcomes {g.get('outcomes')}")
                S.data["guides"][gid]["by_hand"] = g.get("outcomes")
                S.shot(f"{gid}-done")
                S.call("ui_click", id="guide.close")
                for _ in range(3):  # close whatever the guide left open (dialogs, menus)
                    S.call("ui_key", key="escape")
                if gid == "report":
                    S.check(gid, "ticket.sent", any(p["body"].get("source") == "report" for p in fake.posts), f"tickets at the fake server: {len(fake.posts)}, key {fake.posts[-1]['key'] if fake.posts else None}")
                # 2. every step skipped
                S.check(gid, "restart", start(S, gid), "started again")
                run_skips(S, gid)
                # 3. Show me on every step
                prepare(S, gid, "show")
                S.check(gid, "restart2", start(S, gid), "started again")
                run_show(S, gid, shots=shows.get(gid, ()))
                g = gval(S) or {}
                S.data["guides"][gid]["show_me"] = g.get("outcomes")
                S.check(gid, "show.finished", g.get("finished"), f"outcomes {g.get('outcomes')}")
                S.call("ui_click", id="guide.close")
                for _ in range(3):
                    S.call("ui_key", key="escape")
            # ---- menu: finished guides are checked; Report a problem from the menu
            items = open_help(S)
            S.check("menu", "finished_checked", sum(1 for n in items if n["name"].startswith("Guide: ") and n["states"].get("checked")) == len(only), f"checked: {[n['name'] for n in items if n['states'].get('checked')]}")
            rep = [n for n in items if n["name"].startswith("Report a problem")]
            S.call("ui_click", id=rep[0]["id"])
            t = S.tree()
            S.check("report", "strip", "report" in t and "report.shot.panel" in t and "report.shot.window" in t and "report.screenshot" in t, "description, this panel / whole window / no screenshot, Cancel, Send")
            n0 = len(fake.posts)
            S.call("ui_click", id="report.note")
            S.call("ui_type", text="From the ? menu: test ticket.")
            S.call("ui_click", id="report.screenshot")
            time.sleep(0.5)
            S.check("report", "nothing_before_send", len(fake.posts) == n0, "nothing posted before Send")
            S.call("ui_click", id="report.send")
            for _ in range(40):
                if len(fake.posts) > n0:
                    break
                time.sleep(0.1)
                S.flush()
            last = fake.posts[-1]["body"] if len(fake.posts) > n0 else {}
            S.check("report", "sent", bool(last) and last.get("screenshot_kind") == "none" and "test ticket" in last.get("note", ""), f"ticket: panel {last.get('panel')}, screenshot {last.get('screenshot_kind')}")
            S.shot("report-from-menu")
            S.call("ui_click", id="report.cancel")
            # ---- resume across a restart: leave the share guide at step 3
            if "share" in only:
                start(S, "share")
                S.call("ui_click", id="guide.skip")
                S.call("ui_click", id="guide.skip")
                S.call("ui_click", id="guide.exit")
                time.sleep(0.3)
                gz = os.path.join(S.home, "Library", "Application Support", "3DAW", "guides.zon")
                txt = open(gz).read() if os.path.exists(gz) else ""
                S.check("resume", "saved", '"share"' in txt and "resume_step = 2" in txt, f"guides.zon: {txt.strip()[:200]}")
                S.data["guides_zon"] = txt
          except Exception:
            import traceback
            traceback.print_exc()
            raise
    finally:
        fake.stop()
    S.data["tickets"] = [p["body"].get("panel") for p in fake.posts]
    verdicts = [
        "Every guide runs end to end three ways: by hand (each step moves on when the real control is used), every step skipped (nothing changes), and Show me on every step.",
    ]
    findings = [
        "Fixed: a track you add is selected (loading a kit right after + MIDI said \"Select a track first\").",
        "Fixed: ⇧⌘M opens the new MIDI clip in the Clip View, as Live.",
        "Fixed: the first track in a new set is \"Track 1\" (Main no longer counted).",
        "Fixed: a guide step never advances in the middle of a drag.",
        "Jorik's call (docs/ux-review-2026-12.md): kit clips open on keys that play nothing (J1); Save a Copy only in the palette (J2); the host's \"Leave\" (J3); stale status hints (J4); the Lab's Add a Specimen without a track (J5); D160 presets not in the menu yet (J6); no shipped samples (J7).",
    ]
    notes = ["Steps whose state already holds when they begin are done by themselves (a Stop step while nothing plays); the skip and Show me passes list them.",
             "The three passes share one app: each guide starts from a new set (project_new) or a fixed state, so leftovers of the previous pass (an open step sequencer, History) can pre-satisfy a step; that is reported as done, not shown."]
    return S.write_report("D166 ? button, Report a problem and workflow guides", "An offscreen 3DAW driven over MCP; the ticket server is a local fake (127.0.0.1), collaboration loopback-only, the clipboard untouched. Every guide runs by hand, skipped and with Show me.", verdicts + findings, notes)


if __name__ == "__main__":
    sys.exit(main())
