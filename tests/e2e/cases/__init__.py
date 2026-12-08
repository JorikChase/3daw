"""Case registry and the per-case context. Each module in this package registers cases with
`@case(...)`; run.py imports them all. A case is `fn(ctx)`; it checks with ctx.run.check /
require and wraps slow parts in `with ctx.step(name, cap)`."""
import os, shutil, subprocess, time

import harness as H

REGISTRY = []


def case(name, cap=60, tags=(), order=50):
    def deco(fn):
        REGISTRY.append({"name": name, "fn": fn, "cap": float(cap), "tags": list(tags), "order": order, "doc": (fn.__doc__ or "").strip().splitlines()[0] if fn.__doc__ else ""})
        return fn
    return deco


GOLDEN_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "goldens")


class Ctx:
    def __init__(self, run, app, root, out, update_goldens=False, cap_scale=1.0):
        self.run, self.app, self.root, self.out = run, app, root, out
        self.update_goldens, self.cap_scale = update_goldens, cap_scale
        self.m = None
        self.media_dir = os.path.join(root, "media")
        self.files_dir = os.path.join(root, "files")
        os.makedirs(self.media_dir, exist_ok=True)
        os.makedirs(self.files_dir, exist_ok=True)
        self._project_n = 0

    # ---- lifecycle
    def ensure_app(self):
        """Start the app if it is not running; relaunch it if it does not answer within 10 s."""
        if self.app.alive() and self.m is not None:
            try:
                self.m.rpc("tools/call", {"name": "status_get", "arguments": {}}, timeout=10)
                return
            except (H.StepTimeout, H.AppDied, H.ToolError):
                self.app.kill()
        self.app.kill()
        self.app.start()
        self.m = H.Mcp(self.app.port, self.run)
        self.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "3daw-e2e", "version": "1"}})

    def fresh_project(self, c):
        """Every case starts from an empty project in its own folder, Classic look, default layout."""
        m = self.m
        self._project_n += 1
        path = os.path.join(self.root, "projects", f"{self._project_n:02d}-{c['name']}", "Case.3daw")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        try:
            m.call("transport_stop")
        except H.ToolError:
            pass
        m.call("project_new", path=path)
        ph = m.call("status_get").get("playhead", 0)
        if ph != 0 and not getattr(self, "_playhead_noted", False):
            self._playhead_noted = True  # once per run, on the first case it shows up in
            self.run.known_issue(False, "project_new starts the new project at tick 0",
                                 "project_new / project_open keep the previous project's playhead", {"playhead": ph})
        m.call("transport_locate", tick=0)
        m.call("ui_key", key="escape")  # close any palette/menu/dialog left open
        if m.call("ui_theme_list").get("current") != "classic":
            m.call("ui_theme_set", id="classic")
        m.call("workspace_switch", name="3daw_default")
        m.call("ui_menu_style", style="list")
        self.project_path = path
        self.silence_main()

    def silence_main(self):
        """Main track muted at -60 dB: playback runs the engine (meters, analysis, recording)
        but nothing reaches the speakers. Needed again after project_open_* replaces the project."""
        for t in self.m.call("project_get").get("tracks", []):
            if t.get("role") == "main":
                self.m.call("track_set_gain", track=t["id"], db=-60)
                self.m.call("track_set_mute", track=t["id"], on=True)

    def main_id(self):
        return next(t["id"] for t in self.m.call("project_get").get("tracks", []) if t.get("role") == "main")

    def render(self, start, end, name):
        """render_offline through an audible Main (offline: nothing reaches the speakers; the
        transport is stopped first), then silence Main again. Returns (sr, ch, samples, result)."""
        m = self.m
        m.call("transport_stop")
        main = self.main_id()
        m.call("track_set_mute", track=main, on=False)
        m.call("track_set_gain", track=main, db=0)
        try:
            path = self.file(name)
            r = m.call("render_offline", start=start, end=end, path=path)
        finally:
            self.silence_main()
        sr, ch, s = H.read_wav(H.guard_path(path, [self.root]))
        self.run.case["artifacts"].append(path)
        return sr, ch, s, r

    def needs_audio(self):
        if not self.app.audio:
            raise H.Skip("needs the audio engine (run without --no-audio)")

    def play(self, settle=0.0):
        """Start the transport and wait until the playhead moves."""
        self.needs_audio()
        self.m.call("transport_play")
        p0 = self.m.call("status_get")["playhead"]
        H.wait_until(self.run, lambda: self.m.call("status_get")["playhead"] != p0, "playhead moves", cap=3)
        if settle:
            time.sleep(settle)

    def step(self, name, cap=30):
        return self.run.step(name, cap * self.cap_scale)

    # ---- shortcuts
    def check(self, *a, **k):
        return self.run.check(*a, **k)

    def known_issue(self, *a, **k):
        return self.run.known_issue(*a, **k)

    def require(self, *a, **k):
        return self.run.require(*a, **k)

    def tree(self):
        return self.m.call("ui_get_tree")

    def wait_tree(self, pred, what, cap=5.0):
        """Poll the UI tree until pred(tree) is truthy (frames land asynchronously)."""
        holder = {}

        def p():
            holder["t"] = self.tree()
            return pred(holder["t"])
        H.wait_until(self.run, p, what, interval=0.05, cap=cap)
        return holder["t"]

    def file(self, name):
        """A path inside the run folder (exports, renders); guarded against cloud placeholders."""
        return H.guard_path(os.path.join(self.files_dir, name), [self.root])

    def shot(self, name, node=None):
        png = self.m.screenshot(node)
        return png, self.run.attach(name, png)
