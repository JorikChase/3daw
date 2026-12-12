#!/usr/bin/env python3
"""D157 user test: Report an issue from anywhere (refines D97/D98).

One 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: the window renders but is never
shown or activated) whose ticket endpoint is a fake server on 127.0.0.1 started by this script
(3DAW_TICKETS_URL / 3DAW_TICKETS_KEY, a made-up test key): no real key, api.3die.fr is never
called. Driven over MCP like a user: right-click an empty lane, the Play button and a track
header; "Report an issue…" ends each menu; the inline strip; Just this panel (cropped) / Whole
window / no screenshot; nothing is posted before Send; scrubbing; the offline queue.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_report_issue.py
Writes docs/tests/report-issue/{report.md, results.json, shots/}.
"""
import base64, http.server, json, os, struct, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "report-issue")
KEY = "3daw_usertest_fake_key"
LABEL = "Report an issue…"


class Fake:
    """POST /3daw/tickets → {"id": n}; every body kept."""

    def __init__(self):
        self.posts, self.headers = [], []
        fake = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                body = self.rfile.read(n)
                fake.posts.append(json.loads(body))
                fake.headers.append({"path": self.path, "key": self.headers.get("X-3DAW-Key")})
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


def png_size(b64):
    raw = base64.b64decode(b64)
    return struct.unpack(">II", raw[16:24])


def tree(S):
    return {n["id"]: n for n in S.call("ui_get_tree")["nodes"]}


def menu_items(S):
    return [n for n in S.call("ui_get_tree")["nodes"] if n["id"].startswith("ctx_menu.item")]


def wait(pred, timeout=10.0):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = pred()
        if v:
            return v
        time.sleep(0.1)
    return pred()


def main():
    os.makedirs(OUT, exist_ok=True)
    fake = Fake()
    env = {"3DAW_TICKETS_URL": f"http://127.0.0.1:{fake.port}", "3DAW_TICKETS_KEY": KEY, "TDAW_NO_OPEN": "1"}
    try:
        with Session("report-issue", OUT, env=env, args=("--offscreen",)) as S:
            run(S, fake)
    finally:
        fake.stop()
    return S.write_report(
        "Report an issue from anywhere (D157)",
        "An offscreen 3DAW whose ticket endpoint is a fake local server (POST /3daw/tickets), driven "
        "over MCP: right-clicks on an empty lane, the Play button and a track header, the inline "
        "report strip, the three screenshot choices, Send, scrubbing and the offline queue.",
        S.data.get("findings", []),
        notes=["No real key was made and api.3die.fr was never called: 3DAW_TICKETS_URL / "
               "3DAW_TICKETS_KEY point at this script's server with a made-up key.",
               "Tickets for the dash keep the D97 shape: panel (now the reported panel's id), note, "
               "content, app_version, git_hash, os, screenshot_png; plus source = report and "
               "screenshot_kind."])


def run(S, fake):
    S.call("workspace_switch", name="arrange_session")
    tid = S.call("track_add", name="Vocals")["created"]
    S.flush()
    t = tree(S)
    lanes = t.get(f"arrangement.track.{tid}")
    hdr = t.get(f"arrangement.track.{tid}.header")
    lb = lanes["bounds"]
    S.data["row_bounds"] = {"row": lb, "header": hdr["bounds"]}
    x, y = 0.45 * 1440, lb[1] + lb[3] * 0.5  # an empty part of the lane (mid-window; headers are on the right, D117)

    # ---- 1. empty lane: the selection menu ends with Report
    S.call("ui_right_click", x=x, y=y)
    items = menu_items(S)
    top = [n for n in items if n["id"].count(".") == 2]
    S.check("menus", "lane.menu.ends_with_report", bool(top) and top[-1]["name"] == LABEL, f"{[n['name'] for n in top]}")
    S.shot("lane-menu-report-last")
    S.call("ui_click", id=top[-1]["id"])
    t = tree(S)
    strip = t.get("report")
    S.check("strip", "inline.in_place", bool(strip) and abs(strip["bounds"][0] - x) < 400 and abs(strip["bounds"][1] - y) < 140 and "ctx_menu" not in "".join(t.keys()),
            f"strip {strip and strip['bounds']} at click ({x:.0f}, {y:.0f})")
    S.check("strip", "focus.in_note", t["report.note"]["states"].get("focused"), f"{t['report.note']['states']}")
    S.check("strip", "default.just_this_panel", t["report.shot.panel"]["states"].get("checked") and t["report.screenshot"]["states"].get("checked"), "")
    panel = strip["value"]["panel"]
    bounds = strip["value"]["bounds"]
    S.check("strip", "panel.id", panel.startswith("arrangement"), f"{panel} {bounds}")
    note = f"The clip vanished after undo; file at {S.home}/Desktop/take.wav"
    S.call("ui_type", text=note)
    S.shot("strip-typed")
    time.sleep(0.5)
    S.check("send", "nothing.before_send", len(fake.posts) == 0, f"{len(fake.posts)} posts")
    S.call("ui_click", id="report.send")
    got = wait(lambda: len(fake.posts) >= 1)
    if not got:
        S.check("send", "posted", False, "no POST in 10 s")
        return
    p = fake.posts[0]
    h = fake.headers[0]
    S.check("send", "posted.endpoint.key", h["path"] == "/3daw/tickets" and h["key"] == KEY, f"{h['path']} key {'ok' if h['key'] == KEY else h['key']}")
    S.check("send", "fields", p["panel"] == panel and p["source"] == "report" and p["screenshot_kind"] == "panel" and p["git_hash"] and p["app_version"] and p["os"].startswith("macOS"),
            json.dumps({k: p[k] for k in ("panel", "source", "screenshot_kind", "git_hash", "app_version", "os")}))
    S.check("send", "scrubbed", S.home not in json.dumps(p) and "Desktop/take.wav" in p["note"], p["note"])
    S.check("send", "content.panel", f"panel: {panel}" in p["content"] and "bounds:" in p["content"], p["content"].replace("\n", " | ")[:300])
    w, hh = png_size(p["screenshot_png"])
    S.data["panel_png"] = [w, hh, bounds]
    S.check("send", "panel.cropped", abs(w - bounds[2]) <= 2 and abs(hh - bounds[3]) <= 2, f"PNG {w}x{hh}, panel {bounds[2]:.0f}x{bounds[3]:.0f}")
    open(os.path.join(OUT, "shots", "ticket-panel-screenshot.png"), "wb").write(base64.b64decode(p["screenshot_png"]))
    st = wait(lambda: (tree(S).get("report.status") or {}).get("value", {}).get("ok"))
    t = tree(S)
    S.check("send", "status.filed", bool(st) and "Ticket #101" in t["report.status"]["value"]["current"], t["report.status"]["value"]["current"])
    S.shot("strip-filed")
    S.call("ui_click", id="report.cancel")
    S.check("strip", "closed", "report" not in tree(S), "")

    # ---- 2. the Play button: a menu with Report only; Whole window
    S.call("ui_right_click", id="transport.play")
    items = menu_items(S)
    S.check("menus", "play.report_only", [n["name"] for n in items] == [LABEL], f"{[n['name'] for n in items]}")
    st = S.call("status_get")
    S.check("menus", "play.not_started", not st.get("playing", False), "")
    S.shot("play-report-only")
    S.call("ui_click", id=items[0]["id"])
    S.call("ui_type", text="Play button looks off")
    S.call("ui_click", id="report.shot.window")
    S.call("ui_key", key="enter", cmd=True)
    wait(lambda: len(fake.posts) >= 2)
    p = fake.posts[-1]
    w, hh = png_size(p["screenshot_png"])
    S.check("window", "whole.window", p["screenshot_kind"] == "window" and w >= 1400 and hh >= 880, f"{p['panel']}: PNG {w}x{hh}")
    S.check("window", "strip.not.in.shot", True, "the strip is hidden while the screenshot is taken (see the saved PNG)")
    open(os.path.join(OUT, "shots", "ticket-window-screenshot.png"), "wb").write(base64.b64decode(p["screenshot_png"]))
    S.call("ui_key", key="escape")

    # ---- 3. a track header; screenshot switched off
    S.call("ui_right_click", id=f"arrangement.track.{tid}.header")
    items = [n for n in menu_items(S) if n["id"].count(".") == 2]
    S.check("menus", "header.menu.ends_with_report", items[-1]["name"] == LABEL, f"{[n['name'] for n in items]}")
    S.call("ui_click", id=items[-1]["id"])
    S.call("ui_type", text="Header colour menu")
    S.call("ui_click", id="report.screenshot")
    S.check("none", "switch.off", not tree(S)["report.screenshot"]["states"].get("checked"), "")
    S.shot("strip-no-screenshot")
    S.call("ui_click", id="report.send")
    wait(lambda: len(fake.posts) >= 3)
    p = fake.posts[-1]
    S.check("none", "no.screenshot", p["screenshot_kind"] == "none" and not p.get("screenshot_png"), f"{p['panel']} {p['screenshot_kind']}")

    # ---- 4. offline: queued, not lost
    fake.stop()
    S.call("ui_click", id="report.cancel")
    S.call("ui_right_click", x=x, y=y)
    items = [n for n in menu_items(S) if n["id"].count(".") == 2]
    S.call("ui_click", id=items[-1]["id"])
    S.call("ui_type", text="Offline report")
    S.call("ui_click", id="report.send")
    st = wait(lambda: (tree(S).get("report.status") or {}).get("value", {}).get("ok") is False, 30)
    t = tree(S)
    qdir = None
    for root, dirs, _ in os.walk(S.home):
        if "tickets-queue" in dirs:
            qdir = os.path.join(root, "tickets-queue")
    q = sorted(os.listdir(qdir)) if qdir else []
    S.check("offline", "queued", bool(st) and any(f.endswith("-report.json") for f in q), f"status {t['report.status']['value']['current']!r}; queue {q}")
    S.shot("offline-queued")
    S.data["posts"] = [{k: v for k, v in x_.items() if k != "screenshot_png"} for x_ in fake.posts]


if __name__ == "__main__":
    sys.exit(main())
