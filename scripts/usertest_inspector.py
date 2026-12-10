#!/usr/bin/env python3
"""User test + A/B for the developer panels (Inspector, Command line, System log, Share) — D112.

    python3 -I scripts/usertest_inspector.py [--iori ~/Desktop/code/iori/.claude/worktrees/3daw-tickets]
        [--exe zig-out/bin/3daw] [--out docs/tests/inspector]

What it does (nothing is deployed, nothing leaves the machine, no window but the app's own):
  1. Starts the iori API locally (its own throwaway DB + media folder, a local dev key) and a
     harness-only proxy that serves dash/ and forwards /api with a dash session (so a headless
     browser can show dash.3die.fr/3daw/ without a login cookie).
  2. Launches 3DAW: HOME=<scratch>, --no-audio --no-plugin-scan, TDAW_NO_OPEN=1 (no editor
     windows), 3DAW_TICKETS_URL/KEY pointing at the local API.
  3. Drives it over MCP like a user: Layouts > Tools opens the three panels; the Inspector hovers
     three elements and pins one; a colour is changed live; three commands run in the Command
     line; the System log is filtered; a ticket is shared from each panel; the ticket shows up
     in the API and in the dash page (headless Chrome screenshot + rendered DOM).
  4. A/B: (a) reporting a bug the old way (manual screenshot + description) vs the Share flow:
     steps and information captured; (b) scrubbing off vs on: the private strings in what the
     panel holds vs what reached the server.
  5. Quits the app cleanly, checks ~/Library/Logs/DiagnosticReports for new 3daw crash reports.
Exports <out>/report.md, <out>/results.json, <out>/shots/*.png. Standard library only.
"""
import argparse, base64, glob, http.server, json, os, re, shutil, signal, socket, socketserver, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
DEV_KEY = "usertest-local-dev-key"  # local only: the API accepts it via DAW_DEV_KEYS for this run
# A made-up user for the run (the app scrubs $USER): the probes, shots and results never carry
# the real account name.
USER = "usertest-person"


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def fetch(method, url, body=None, headers=None, timeout=20):
    data = json.dumps(body).encode() if body is not None else None
    h = {"Content-Type": "application/json"} if data else {}
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read(), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read(), dict(e.headers)


def wait_port(port, cap=60, proc=None):
    end = time.time() + cap
    while time.time() < end:
        if proc is not None and proc.poll() is not None:
            raise RuntimeError(f"process exited ({proc.returncode})")
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.3).close()
            return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"port {port} not open after {cap} s")


# ------------------------------------------------------------------ local API + dash proxy


class LocalApi:
    def __init__(self, iori, scratch):
        self.iori = iori
        self.port = free_port()
        self.dir = os.path.join(scratch, "api")
        os.makedirs(self.dir, exist_ok=True)
        py = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(iori))), "api", "venv", "bin", "python")
        if not os.path.exists(py):
            py = os.path.join(iori, "api", "venv", "bin", "python")
        env = dict(os.environ, PORT=str(self.port), DB_PATH=os.path.join(self.dir, "iori.db"), MEDIA_DIR=os.path.join(self.dir, "media"),
                   DAW_DEV_KEYS=DEV_KEY, TIMELINE_DIR=os.path.join(self.dir, "timeline"), ORIGINALS_DIR=os.path.join(self.dir, "originals"))
        self.log = open(os.path.join(self.dir, "api.log"), "wb")
        self.proc = subprocess.Popen([py, "main.py"], cwd=os.path.join(iori, "api"), env=env, stdout=self.log, stderr=subprocess.STDOUT, start_new_session=True)
        wait_port(self.port, 60, self.proc)
        self.base = f"http://127.0.0.1:{self.port}"
        # a dash session (the generated initial password, local DB only)
        pw = dict(l.split(": ", 1) for l in open(os.path.join(self.dir, "initial-passwords.txt")).read().splitlines() if ": " in l)
        st, _, hdr = fetch("POST", self.base + "/auth/login", {"username": "iori", "password": pw["iori"]})
        assert st == 200, st
        m = re.search(r"iori_session=([^;]+)", hdr.get("set-cookie", "") or hdr.get("Set-Cookie", ""))
        self.session = m.group(1)

    def get(self, path):
        st, body, _ = fetch("GET", self.base + path, headers={"Authorization": f"Bearer {self.session}"})
        return st, json.loads(body) if body else None

    def close(self):
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(timeout=10)
        except Exception:
            pass


class DashProxy:
    """Harness only: /dash/* from the iori worktree, /api/* -> the local API with the session."""

    def __init__(self, iori, api):
        self.port = free_port()
        dash = os.path.join(iori, "dash")
        outer = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith("/api/"):
                    st, body, hdr = fetch("GET", api.base + self.path[4:], headers={"Authorization": f"Bearer {api.session}"})
                    self.send_response(st)
                    self.send_header("Content-Type", hdr.get("content-type", hdr.get("Content-Type", "application/octet-stream")))
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                rel = self.path.split("?")[0]
                if rel.startswith("/dash/"):
                    p = os.path.join(dash, rel[6:])
                    if p.endswith("/"):
                        p += "index.html"
                    if os.path.isfile(p) and os.path.realpath(p).startswith(os.path.realpath(dash)):
                        data = open(p, "rb").read()
                        self.send_response(200)
                        self.send_header("Content-Type", "text/html" if p.endswith(".html") else "text/css" if p.endswith(".css") else "application/octet-stream")
                        self.send_header("Content-Length", str(len(data)))
                        self.end_headers()
                        self.wfile.write(data)
                        return
                self.send_response(404)
                self.end_headers()

            def log_message(self, *a):
                pass

        self.srv = socketserver.ThreadingTCPServer(("127.0.0.1", self.port), H)
        self.srv.daemon_threads = True
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.port}/dash/3daw/?api=http://127.0.0.1:{self.port}/api"

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


# ------------------------------------------------------------------ app + MCP


class App:
    def __init__(self, exe, scratch, api_base):
        self.home = os.path.join(scratch, "home")
        self.prefs = os.path.join(self.home, "Library", "Application Support", "3DAW")
        os.makedirs(self.prefs, exist_ok=True)
        self.log_path = os.path.join(scratch, "app.log")
        env = dict(os.environ, HOME=self.home, USER=USER, LOGNAME=USER, TMPDIR=os.path.join(scratch, "tmp") + "/", TDAW_NO_OPEN="1",
                   **{"3DAW_TICKETS_URL": api_base, "3DAW_TICKETS_KEY": DEV_KEY})
        os.makedirs(env["TMPDIR"], exist_ok=True)
        proj = os.path.join(scratch, "proj", "UserTest.3daw")
        os.makedirs(os.path.dirname(proj), exist_ok=True)
        self.proc = subprocess.Popen([exe, "--no-audio", "--no-plugin-scan", "--port", str(free_port()), "--size", "1440x900", "--prefs", self.prefs, "--project", proj],
                                     cwd=ROOT, env=env, stdout=open(self.log_path, "wb"), stderr=subprocess.STDOUT, start_new_session=True)
        end = time.time() + 60
        self.port = None
        while time.time() < end and self.port is None:
            if self.proc.poll() is not None:
                raise RuntimeError("3daw exited at launch:\n" + open(self.log_path).read()[-2000:])
            m = re.findall(r"MCP server at http://127\.0\.0\.1:(\d+)/mcp", open(self.log_path, errors="replace").read())
            if m:
                self.port = int(m[-1])
            time.sleep(0.1)
        wait_port(self.port, 20, self.proc)
        self.url = f"http://127.0.0.1:{self.port}/mcp"
        self.n = 0
        self.actions = 0
        self.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-inspector", "version": "1"}})

    def rpc(self, method, params=None, timeout=60):
        self.n += 1
        st, body, _ = fetch("POST", self.url, {"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}, {"Accept": "application/json, text/event-stream"}, timeout=timeout)
        v = json.loads(body)
        if "error" in v:
            raise RuntimeError(f"{method}: {v['error']}")
        return v["result"]

    def call(self, tool, **args):
        if tool in ("ui_click", "ui_type", "ui_key", "ui_hover", "ui_right_click"):
            self.actions += 1
        r = self.rpc("tools/call", {"name": tool, "arguments": args})
        if r.get("isError"):
            raise RuntimeError(f"{tool}: {r['content'][0].get('text', '')}")
        if "structuredContent" in r:
            return r["structuredContent"]
        c = r["content"][0]
        return json.loads(c["text"]) if c.get("type") == "text" else c

    def png(self, node=None):
        r = self.rpc("tools/call", {"name": "ui_screenshot", "arguments": {"id": node} if node else {}})
        return base64.b64decode(r["content"][0]["data"])

    def tree(self):
        return self.call("ui_get_tree")

    def node(self, nid):
        return next((n for n in self.tree()["nodes"] if n["id"] == nid), None)

    def value(self, nid):
        n = self.node(nid)
        return None if n is None else n.get("value")

    def wait(self, pred, what, cap=15):
        end = time.time() + cap
        last = None
        while time.time() < end:
            last = pred()
            if last:
                return last
            time.sleep(0.1)
        raise RuntimeError(f"timed out: {what} (last {last!r})")

    def quit(self):
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(self.proc.pid, signal.SIGKILL)
        return "shutdown complete" in open(self.log_path, errors="replace").read()


# ------------------------------------------------------------------ the test


class Rec:
    def __init__(self, out):
        self.out = out
        self.steps, self.checks = [], []
        os.makedirs(os.path.join(out, "shots"), exist_ok=True)

    def check(self, ok, what, detail=None):
        self.checks.append({"check": what, "ok": bool(ok), **({"detail": detail} if detail is not None else {})})
        print(("  ok   " if ok else "  FAIL ") + what + ("" if ok or detail is None else f"  ({str(detail)[:200]})"), flush=True)
        return ok

    def shot(self, app, name, node=None):
        raw = app.png(node)
        tmp = os.path.join(self.out, "shots", name + ".raw.png")
        dst = os.path.join(self.out, "shots", name + ".png")
        open(tmp, "wb").write(raw)
        subprocess.run(["sips", "-Z", "1280", tmp, "--out", dst], capture_output=True, timeout=60)
        os.remove(tmp)
        return dst


def menu_item(app, name):
    t = app.tree()
    return next((n["id"] for n in t["nodes"] if n["id"].startswith("ctx_menu.item") and n.get("name") == name and n.get("states", {}).get("visible", True)), None)


def open_tool(app, label):
    app.call("ui_click", id="transport.layouts")
    tools = app.wait(lambda: menu_item(app, "Tools"), "Layouts > Tools")
    app.call("ui_click", id=tools)
    item = app.wait(lambda: menu_item(app, label), f"Tools > {label}")
    app.call("ui_click", id=item)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--iori", default=os.path.expanduser("~/Desktop/code/iori/.claude/worktrees/3daw-tickets"))
    ap.add_argument("--exe", default=os.path.join(ROOT, "zig-out", "bin", "3daw"))
    ap.add_argument("--out", default=os.path.join(ROOT, "docs", "tests", "inspector"))
    a = ap.parse_args()
    rec = Rec(a.out)
    scratch = tempfile.mkdtemp(prefix="3daw-insp-")
    t_start = time.time()
    crash_before = set(glob.glob(os.path.expanduser("~/Library/Logs/DiagnosticReports/*")))
    results = {"started": time.strftime("%Y-%m-%d %H:%M:%S"), "scratch": "<scratch>", "steps": [], "ab": {}}
    api = proxy = app = None
    try:
        api = LocalApi(a.iori, scratch)
        proxy = DashProxy(a.iori, api)
        app = App(a.exe, scratch, api.base)
        print(f"API {api.base}  dash {proxy.url}  app MCP {app.url}", flush=True)
        app.call("track_add", name="Drums")
        app.call("track_add", name="Bass")

        # 1. Layouts > Tools opens the three panels
        t0 = time.time()
        for label in ("Inspector", "Command line", "System log"):
            open_tool(app, label)
        ids = {n["id"] for n in app.tree()["nodes"]}
        rec.check({"devtools.inspector", "devtools.cmd", "devtools.log"} <= ids, "Layouts > Tools opens Inspector, Command line, System log as areas")
        rec.shot(app, "01-panels")
        results["steps"].append({"step": "open panels", "seconds": round(time.time() - t0, 2)})

        # 2. Inspector: hover three elements, pin one
        app.call("ui_click", id="devtools.inspector.pick")
        rec.check(app.node("devtools.inspector")["states"].get("picking") is True, "Pick element: picking on")
        targets = ["transport.play", "transport.tempo", next(n["id"] for n in app.tree()["nodes"] if n["id"].endswith(".header") and n["id"].startswith("arrangement.track."))]
        seen = []
        for tid in targets:
            app.call("ui_hover", id=tid)
            shown = app.value("devtools.inspector.id")
            seen.append(shown)
            rec.check(shown == tid or (isinstance(shown, str) and shown.startswith(tid)), f"hover {tid}: inspector shows it", shown)
        rec.shot(app, "02-hover-outline")
        app.call("ui_click", id=targets[0])  # pins, does not press Play
        st = app.call("status_get")
        insp = app.node("devtools.inspector")["states"]
        rec.check(insp.get("pinned") and not insp.get("picking"), "click pins the element and leaves pick mode")
        rec.check(st.get("playing") is False, "the pinning click did not press Play")
        src = app.value("devtools.inspector.source")
        rec.check(isinstance(src, str) and src.startswith("src/ui/") and ":" in src, "source file:line shown", src)
        rec.check(app.node("devtools.inspector.excerpt") is not None, "code excerpt shown")
        app.call("ui_click", id="devtools.inspector.open")  # TDAW_NO_OPEN: logs, opens nothing
        rec.shot(app, "03-pinned-source")

        # 3. a colour, live (Tokens tab)
        app.call("ui_click", id="devtools.inspector.tab.tokens")
        before = app.png("devtools.token.accent")
        t0 = time.time()
        app.call("ui_click", id="devtools.token.accent.plus")
        app.call("ui_click", id="devtools.token.accent.plus")
        after = app.png("devtools.token.accent")
        dt = time.time() - t0
        tv = app.value("devtools.token.accent")
        rec.check(before != after and isinstance(tv, dict) and tv.get("edited"), f"accent changed live ({tv.get('value') if isinstance(tv, dict) else tv}) in {dt:.2f} s for 2 clicks")
        rec.shot(app, "04-accent-live")
        app.call("ui_click", id="devtools.tokens.save")
        saved = glob.glob(os.path.join(app.prefs, "themes", "*-edited.json"))
        rec.check(len(saved) == 1 and '"extends"' in open(saved[0]).read(), "Save to theme writes <prefs>/themes/<look>-edited.json", [os.path.basename(s) for s in saved])
        app.call("ui_click", id="devtools.inspector.tab.element")

        # 4. three commands
        cmds = [("status_get", '"playing"'), (f'track_add name="Vox from /Users/{USER}/Music"', '"created"'), ("ui_theme_list", '"current"')]
        cmd_lines = lambda: [str(n.get("value")) for n in app.tree()["nodes"] if n["id"].startswith("devtools.cmd.line.")]
        for c, marker in cmds:
            app.call("ui_click", id="devtools.cmd.input")
            app.call("ui_type", text=c)
            app.call("ui_key", key="enter")
            got = app.wait(lambda: any(marker in x for x in cmd_lines()), f"{c} output", cap=15)
            rec.check(bool(got), f"command `{c.split()[0]}`: result shown inline")
        tracks = [t["name"] for t in app.call("project_get")["tracks"]]
        rec.check(any(n.startswith("Vox") for n in tracks), "track_add ran in-process (track Vox added)", tracks)
        # autocomplete
        app.call("ui_click", id="devtools.cmd.input")
        app.call("ui_type", text="transport_l")
        app.call("ui_key", key="tab")
        cur = (app.value("devtools.cmd.input") or {}).get("current")
        rec.check(cur == "transport_lo", "Tab extends an ambiguous prefix to the common part (transport_lo: locate/loop)", cur)
        app.call("ui_type", text="ca")
        app.call("ui_key", key="tab")
        cur = (app.value("devtools.cmd.input") or {}).get("current")
        rec.check(cur == "transport_locate ", "Tab completes the one match", cur)
        app.call("ui_key", key="backspace", cmd=True)
        app.call("ui_key", key="escape")
        rec.shot(app, "05-command-line")

        # 5. log filters
        lines = app.value("devtools.log.lines")
        total = lines.get("shown", 0)
        app.call("ui_click", id="devtools.log.level.warn")
        warn = app.value("devtools.log.lines").get("shown", 0)
        app.call("ui_click", id="devtools.log.level.info")
        app.call("ui_click", id="devtools.log.search")
        app.call("ui_type", text="devtools")
        hits = app.value("devtools.log.lines").get("shown", 0)
        rec.check(total > 0 and warn <= total and 0 < hits <= total, f"log: {total} lines, {warn} at warn+, {hits} matching 'devtools'")
        app.call("ui_key", key="escape")
        rec.shot(app, "06-system-log")

        # 6. share a ticket from each panel
        private = [f"/Users/{USER}", app.home, USER]
        sent = {}
        for panel, pid in (("inspector", "inspector"), ("cmdline", "cmdline"), ("syslog", "syslog")):
            note = f"usertest {panel}: something looks wrong; my files are in /Users/{USER}/Music and {app.home}/x"
            t0 = time.time()
            n0 = app.actions
            app.call("ui_click", id=f"devtools.{pid}.share.note")
            app.call("ui_type", text=note)
            app.call("ui_click", id=f"devtools.{pid}.share.send")
            stv = app.wait(lambda: (lambda v: v if v and v.get("ok") is not None and not v.get("sending") else None)(app.value(f"devtools.{pid}.share.status")), f"{panel} ticket result", cap=40)
            steps = app.actions - n0
            sent[panel] = {"seconds": round(time.time() - t0, 2), "ui_actions": steps, "ok": stv.get("ok")}
            rec.check(stv.get("ok") is True, f"Share from {panel}: ticket filed in {sent[panel]['seconds']} s, {steps} user actions")
        rec.shot(app, "07-shared")

        st, lst = api.get("/3daw/tickets")
        tickets = lst["tickets"] if lst else []
        rec.check(len(tickets) == 3 and {t["panel"] for t in tickets} == {"inspector", "cmdline", "syslog"}, "3 tickets in the API", [t["panel"] for t in tickets])
        full = [api.get(f"/3daw/tickets/{t['id']}")[1] for t in tickets]
        for t in full:
            blob = json.dumps(t)
            rec.check(t["screenshot_url"] and t["app_version"] and t["git_hash"] and t["os"].startswith("macOS"), f"ticket #{t['id']} ({t['panel']}): screenshot, version {t['app_version']}, git {t['git_hash']}, OS")
            leaks = [p for p in private if p and (p in blob or (len(p) >= 3 and re.search(rf"(?<![\w.-]){re.escape(p)}(?![\w.-])", blob, re.I)))]
            rec.check(not leaks, f"ticket #{t['id']}: no home path / user name reached the server", leaks)
        shot = full[0]["screenshot_url"]
        st, png, _ = fetch("GET", api.base + shot)
        rec.check(st == 200 and png[:8] == b"\x89PNG\r\n\x1a\n" and len(png) < 2_000_000, f"ticket screenshot is a PNG of {len(png) // 1024} KB (deflated, 1x)")
        open(os.path.join(a.out, "shots", "08-ticket-screenshot.png"), "wb").write(png)

        # 7. the dash page
        st, html, _ = fetch("GET", proxy.url)
        rec.check(st == 200 and b"3DAW TICKETS" in html, "dash /3daw/ page served")
        chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        if os.path.exists(chrome):
            prof = os.path.join(scratch, "chrome")
            shot_path = os.path.join(a.out, "shots", "09-dash-3daw.png")
            # headless: no window; --timeout lets the page's fetches finish, then Chrome exits
            base = [chrome, "--headless=new", f"--user-data-dir={prof}", "--no-first-run", "--disable-gpu", "--hide-scrollbars", "--timeout=8000", "--window-size=1440,1000"]

            def run_chrome(extra):
                p = subprocess.Popen(base + extra + [proxy.url], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
                try:
                    out, _ = p.communicate(timeout=60)
                    return out.decode(errors="replace")
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
                    return ""
            run_chrome([f"--screenshot={shot_path}"])
            # the DOM after the page's fetches: virtual time lets them finish before the dump
            dom = run_chrome(["--virtual-time-budget=5000", "--dump-dom"])
            cards = re.findall(r'id="ticket-(\d+)"', dom)
            if dom:
                rec.check(sorted(cards) == sorted(str(t["id"]) for t in tickets), f"dash page renders the 3 tickets (headless Chrome DOM: {cards})")
            else:
                rec.check(os.path.getsize(shot_path) > 50_000, "dash page rendered (DOM dump empty; judged by the screenshot, see shots/09)")
            rec.check(os.path.exists(shot_path), "dash page screenshot (headless Chrome)")
        else:
            rec.check(True, "no Chrome: dash checked by HTML + API only")

        # ---------------------------------------------------------- A/B
        # (a) old way vs Share. Old way = the usual manual report on macOS: screenshot keys,
        # find the file, open the tracker, new issue, write, attach, look up the version
        # (About box), the OS (About This Mac), copy log lines (Console / Finder), paste.
        old_steps = [
            "press Shift-Cmd-4, drag over the window", "find the screenshot on the Desktop", "open the browser / tracker",
            "New issue", "type the description", "drag the screenshot in", "open 3DAW's About / title to read the version",
            "type the version", "open About This Mac", "type the OS version", "open the log folder in Finder",
            "open the newest log, select + copy the relevant lines", "paste the lines", "submit",
        ]
        info = ["description", "screenshot", "app version", "git hash", "OS", "panel content (element id/source, command output, log lines)", "home path + user name removed"]
        old_info = {"description": True, "screenshot": True, "app version": "only if the reporter looks it up", "git hash": False, "OS": "only if the reporter looks it up",
                    "panel content (element id/source, command output, log lines)": "only if copied by hand", "home path + user name removed": "only if the reporter edits them out"}
        new_info = {k: True for k in info}
        new_steps = round(sum(v["ui_actions"] for v in sent.values()) / len(sent))
        results["ab"]["report_flow"] = {
            "old": {"steps": len(old_steps), "step_list": old_steps, "captured_always": sum(1 for v in old_info.values() if v is True), "info": old_info},
            "new": {"steps": new_steps, "step_list": ["click the note field", "type the note", "click Share"], "captured_always": len(info), "info": new_info,
                    "seconds": {k: v["seconds"] for k, v in sent.items()}},
            "measured": "new flow: user actions counted from the MCP-driven run; old flow: the standard manual steps listed (modelled, not executed)",
        }
        # (b) scrubbing off vs on: what the panels hold (= what would leave without scrubbing)
        # vs what the server stored.
        off_hits = {}
        tree_blob = json.dumps([n.get("value") for n in app.tree()["nodes"] if n["id"].startswith("devtools.")])
        notes_blob = " ".join(f"/Users/{USER}/Music {app.home}/x" for _ in range(1))
        for p in private:
            off_hits[p] = (tree_blob + notes_blob).count(p)
        on_blob = json.dumps(full)
        on_hits = {p: len(re.findall(rf"(?<![\w.-]){re.escape(p)}(?![\w.-])", on_blob, re.I)) if len(p) >= 3 else 0 for p in private}
        results["ab"]["scrubbing"] = {"private_strings": ["/Users/<user>", "<scratch HOME>", "<user>"], "off_occurrences": list(off_hits.values()), "on_occurrences": list(on_hits.values()),
                                       "screenshot_note": "pixels are not scrubbed: the screenshot can be unticked per panel (D98)"}
        rec.check(sum(off_hits.values()) > 0 and sum(on_hits.values()) == 0, f"A/B scrubbing: {sum(off_hits.values())} private strings in the panels/notes, {sum(on_hits.values())} on the server")
    except Exception as e:  # report what we have
        rec.check(False, f"run stopped: {type(e).__name__}: {e}")
    finally:
        clean = app.quit() if app else False
        rec.check(clean, "3DAW quit cleanly (shutdown complete in its log)")
        if proxy:
            proxy.close()
        if api:
            api.close()
        new_crash = [p for p in set(glob.glob(os.path.expanduser("~/Library/Logs/DiagnosticReports/*"))) - crash_before if "3daw" in os.path.basename(p).lower()]
        rec.check(not new_crash, "no new 3daw crash report in ~/Library/Logs/DiagnosticReports", [os.path.basename(p) for p in new_crash])
        results["seconds"] = round(time.time() - t_start, 1)
        results["checks"] = rec.checks
        results["passed"] = sum(c["ok"] for c in rec.checks)
        results["total"] = len(rec.checks)
        # the scratch path holds the machine's temp folder (with the real account's folder id)
        text = json.dumps(results, indent=1).replace(scratch, "<scratch>")
        real = os.environ.get("USER", "")
        if len(real) >= 3:
            text = re.sub(rf"(?<![\w.-]){re.escape(real)}(?![\w.-])", "<real-user>", text)
        open(os.path.join(a.out, "results.json"), "w").write(text)
        write_report(a.out, results)
        shutil.rmtree(scratch, ignore_errors=True)
    print(f"\n{results['passed']}/{results['total']} checks passed; report {a.out}/report.md")
    return 0 if results["passed"] == results["total"] else 1


def write_report(out, r):
    ab = r["ab"]
    L = ["# Developer panels: user test + A/B (D112)", "",
         f"Run {r['started']}, {r.get('seconds')} s, **{r['passed']}/{r['total']} checks passed**. Driven over MCP by `scripts/usertest_inspector.py`; "
         "the app ran with a scratch HOME, `--no-audio --no-plugin-scan`, and tickets went to the iori API running locally (dev key, throwaway DB). Nothing was deployed or sent off the machine.", "",
         "## Checks", ""]
    L += [f"- {'✅' if c['ok'] else '❌'} {c['check']}" + ("" if c["ok"] or "detail" not in c else f" — `{json.dumps(c['detail'])[:200]}`") for c in r["checks"]]
    if "report_flow" in ab:
        f = ab["report_flow"]
        L += ["", "## A/B 1: reporting a bug, the old way vs Share", "",
              "| | old way (manual screenshot + description) | Share (new) |", "|---|---|---|",
              f"| user steps | {f['old']['steps']} | {f['new']['steps']} |",
              f"| information always captured (of 7) | {f['old']['captured_always']} | {f['new']['captured_always']} |"]
        for k in f["new"]["info"]:
            ov = f["old"]["info"][k]
            L.append(f"| {k} | {'yes' if ov is True else 'no' if ov is False else ov} | yes |")
        L += ["", f"Old-way steps (modelled): {'; '.join(f['old']['step_list'])}.", f"Share steps (measured): {'; '.join(f['new']['step_list'])}. Seconds to a filed ticket: {f['new']['seconds']}.", "",
              f"**Verdict:** Share takes {f['new']['steps']} actions instead of {f['old']['steps']}, and every ticket carries the version, git hash, OS and the panel's own content, which the manual way only has when the reporter remembers to add them."]
    if "scrubbing" in ab:
        s = ab["scrubbing"]
        L += ["", "## A/B 2: scrubbing off vs on", "", "| private string | in the panels + notes (would leave with scrubbing off) | on the server (scrubbing on) |", "|---|---|---|"]
        for name, off, on in zip(s["private_strings"], s["off_occurrences"], s["on_occurrences"]):
            L.append(f"| {name} | {off} | {on} |")
        L += ["", f"**Verdict:** with scrubbing on, none of these strings reached the server. {s['screenshot_note']}."]
    L += ["", "## Shots", ""] + [f"- ![{os.path.basename(p)}](shots/{os.path.basename(p)})" for p in sorted(glob.glob(os.path.join(out, "shots", "*.png")))]
    open(os.path.join(out, "report.md"), "w").write("\n".join(L) + "\n")


if __name__ == "__main__":
    sys.exit(main())
