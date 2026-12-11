#!/usr/bin/env python3
"""Shared harness for the scripts/usertest_<part>.py user tests (standard library only).

Each test launches its own 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, file dialogs on the
MCP stub, so nothing but the app window opens), drives it over MCP, asserts every step, takes a
screenshot per step and writes docs/tests/<part>/{report.md, results.json, shots/}.

    from usertest_lib import Session
    with Session("live-selection", out) as S:
        S.check("step", "id", ok, "detail")
        S.shot("name")
        S.ab("A vs B", {...})
    S.write_report(title, intro, verdicts, findings)
"""
import glob, json, os, shutil, signal, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, Q  # noqa: E402,F401

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIAG = os.path.expanduser("~/Library/Logs/DiagnosticReports")


def crash_reports():
    return set(glob.glob(os.path.join(DIAG, "3daw-*.ips")))


def launch(binary, home, env_extra=None, args=()):
    """Start 3DAW; returns (proc, port, project_folder). The MCP port comes from the log line
    (the --port flag is not honoured). `args`: extra flags (e.g. --headless)."""
    os.makedirs(home, exist_ok=True)
    logp = os.path.join(home, "app.log")
    log = open(logp, "w")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub")
    env.update(env_extra or {})
    p = subprocess.Popen([os.path.abspath(binary), "--no-audio", "--no-plugin-scan"] + list(args), stdout=log, stderr=subprocess.STDOUT, env=env, cwd=REPO)
    folder = None
    for _ in range(240):
        time.sleep(0.25)
        text = open(logp, errors="replace").read()
        for line in text.splitlines():
            if line.startswith("3DAW: project "):
                folder = line[len("3DAW: project "):].strip()
        if "MCP server at" in text:
            url = text.split("MCP server at ", 1)[1].split()[0]
            return p, int(url.rsplit(":", 1)[1].split("/")[0]), folder
        if p.poll() is not None:
            raise RuntimeError("3DAW exited:\n" + text[-4000:])
    p.kill()
    raise RuntimeError("no MCP server line in the log")


class Session:
    def __init__(self, part, out, binary="zig-out/bin/3daw", env=None, args=()):
        self.part, self.out, self.binary, self.env, self.args = part, os.path.abspath(out), binary, env or {}, tuple(args)
        self.rows, self.shots, self.data, self.abs = [], [], {}, []
        self.n_shot = 0

    # ---- lifecycle
    def __enter__(self):
        shots = os.path.join(self.out, "shots")
        shutil.rmtree(shots, ignore_errors=True)
        shutil.rmtree(os.path.join(self.out, "audio"), ignore_errors=True)
        os.makedirs(shots)
        self.scratch = tempfile.mkdtemp(prefix=f"3daw-ut-{self.part}-")
        self.home = os.path.join(self.scratch, "home")
        self.crashes0 = crash_reports()
        self.proc, self.port, self.project_folder = launch(self.binary, self.home, self.env, self.args)
        self.m = Mcp(self.port)
        self.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": f"usertest-{self.part}", "version": "0"}})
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
        new = sorted(crash_reports() - self.crashes0)
        self.check("harness", "no.crash_report", not new, f"new DiagnosticReports: {[os.path.basename(x) for x in new]}" if new else "none")
        self.data["wall_seconds"] = round(time.time() - self.t_start, 1)
        self.data["app_log_tail"] = open(os.path.join(self.home, "app.log"), errors="replace").read()[-1500:]
        shutil.rmtree(self.scratch, ignore_errors=True)
        return True  # the failure is a row in the report, not a traceback

    # ---- MCP shorthands
    def call(self, tool, **a):
        return self.m.call(tool, **a)

    def tree(self):
        return {n["id"]: n for n in self.m.call("ui_get_tree")["nodes"]}

    def flush(self, n=1):
        """Headless engine: let queued transport/edit requests reach the audio graph."""
        self.m.call("engine_advance", samples=n)
        time.sleep(0.05)

    # ---- results
    def check(self, step, cid, ok, detail=""):
        self.rows.append({"step": step, "id": cid, "pass": bool(ok), "detail": str(detail)})
        print(f"  [{'PASS' if ok else 'FAIL'}] {step} / {cid}: {detail}")
        return bool(ok)

    def shot(self, name):
        self.n_shot += 1
        time.sleep(0.3)
        fn = f"{self.n_shot:02d}-{name}.png"
        try:
            self.m.shot(os.path.join(self.out, "shots", fn))
            self.shots.append(fn)
        except Exception as e:
            self.check("shots", f"shot.{name}", False, e)

    def ab(self, name, a, b, verdict, metrics):
        """One A/B: a/b are {label, steps: [..], seconds, correct}, verdict a sentence."""
        self.abs.append({"name": name, "A": a, "B": b, "verdict": verdict, "metrics": metrics})

    def passed(self):
        return sum(r["pass"] for r in self.rows), len(self.rows)

    def write_report(self, title, intro, findings, notes=()):
        p, n = self.passed()
        day = time.strftime("%Y-%m-%d")
        json.dump({"part": self.part, "date": day, "passed": p, "total": n, "checks": self.rows, "ab": self.abs,
                   "findings": findings, "shots": self.shots, "data": self.data},
                  open(os.path.join(self.out, "results.json"), "w"), indent=1, ensure_ascii=False, default=str)
        script = f"scripts/usertest_{self.part.replace('-', '_')}.py"
        L = [f"# {title}: user test and A/B", "",
             f"Generated by `{script}` on {day} against a ReleaseFast build. **{p}/{n} checks pass.**", "",
             intro, "", "## Checks", "", "| # | Step | Check | Result | Detail |", "|---|---|---|---|---|"]
        for i, r in enumerate(self.rows, 1):
            L.append(f"| {i} | {r['step']} | `{r['id']}` | {'pass' if r['pass'] else '**FAIL**'} | {r['detail'].replace('|', '/')[:400]} |")
        L += ["", "## A/B", ""]
        for x in self.abs:
            L.append(f"### {x['name']}")
            L.append("")
            L.append("| | Path | Steps | Time | Correct |")
            L.append("|---|---|---|---|---|")
            for k in ("A", "B"):
                s = x[k]
                sec = s.get("seconds")
                L.append(f"| {k} | {s['label']} | {len(s['steps'])}: {', '.join(s['steps'])} | {'' if sec is None else f'{sec:.2f} s'} | {s.get('correct', '')} |")
            L.append("")
            if x.get("metrics"):
                for mk, mv in x["metrics"].items():
                    L.append(f"- {mk}: {mv}")
                L.append("")
            L.append(f"**Verdict:** {x['verdict']}")
            L.append("")
        L += ["## Findings", ""]
        L += [f"- {f}" for f in findings] or ["- none"]
        if notes:
            L += ["", "## Notes", ""] + [f"- {x}" for x in notes]
        L += ["", "## Files", "", "- `shots/`: one screenshot per step (1440 × 900 at 2×).", "- `results.json`: every check, the A/B numbers and the raw data."]
        if os.path.isdir(os.path.join(self.out, "audio")):
            L.append("- `audio/`: " + ", ".join(f"`{f}`" for f in sorted(os.listdir(os.path.join(self.out, "audio")))) + ".")
        open(os.path.join(self.out, "report.md"), "w").write("\n".join(L) + "\n")
        print(f"\n{p}/{n} checks passed -> {self.out}")
        return 0 if p == n else 1


class Timer:
    """Counts user-visible steps and wall time of one path through the UI."""

    def __init__(self, label):
        self.label, self.steps, self.t0, self.seconds = label, [], time.time(), None

    def step(self, s):
        self.steps.append(s)

    def stop(self):
        self.seconds = round(time.time() - self.t0, 3)
        return self

    def as_dict(self, correct):
        return {"label": self.label, "steps": self.steps, "seconds": self.seconds, "correct": correct}


# ---------------------------------------------------------------- PNG pixels (stdlib zlib)

def read_png(path):
    """8-bit RGB/RGBA PNG → (w, h, channels, rows: list of bytearrays). Enough for ui_screenshot."""
    import struct, zlib
    b = open(path, "rb").read()
    assert b[:8] == b"\x89PNG\r\n\x1a\n", path
    pos, idat, w = 8, b"", 0
    while pos < len(b):
        ln = struct.unpack(">I", b[pos:pos + 4])[0]
        typ, body = b[pos + 4:pos + 8], b[pos + 8:pos + 8 + ln]
        if typ == b"IHDR":
            w, h, depth, ctype = struct.unpack(">IIBB", body[:10])
            assert depth == 8 and ctype in (2, 6), (depth, ctype)
            ch = 3 if ctype == 2 else 4
        elif typ == b"IDAT":
            idat += body
        pos += 12 + ln
    raw = zlib.decompress(idat)
    stride = w * ch
    rows, prev, i = [], bytearray(stride), 0
    for _ in range(h):
        f = raw[i]
        line = bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - ch] if x >= ch else 0
            up = prev[x]
            c = prev[x - ch] if x >= ch else 0
            if f == 1:
                line[x] = (line[x] + a) & 255
            elif f == 2:
                line[x] = (line[x] + up) & 255
            elif f == 3:
                line[x] = (line[x] + ((a + up) >> 1)) & 255
            elif f == 4:
                p = a + up - c
                pa, pb, pc = abs(p - a), abs(p - up), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else up if pb <= pc else c)) & 255
        rows.append(line)
        prev = line
    return w, h, ch, rows


def column_ink(png, rect, scale, bg=None, thr=40, bright=False):
    """Per logical column of `rect` (x, y, w, h in window pt): how many device pixels differ
    from the rect's median colour by more than `thr` (a waveform's height). `bright`: count only
    pixels brighter than that colour (a waveform over a body that a fade overlay darkens)."""
    w, h, ch, rows = png
    x0, y0, rw, rh = [int(round(v * scale)) for v in rect]
    if bg is None:
        samp = sorted(tuple(rows[yy][xx * ch:xx * ch + 3]) for yy in range(y0, y0 + rh, 5) for xx in range(x0, x0 + rw, 5))
        bg = samp[len(samp) // 2]
    out = []
    for xx in range(x0, min(x0 + rw, w)):
        n = 0
        for yy in range(y0, min(y0 + rh, h)):
            px = rows[yy][xx * ch:xx * ch + 3]
            d = (px[0] - bg[0]) + (px[1] - bg[1]) + (px[2] - bg[2]) if bright else abs(px[0] - bg[0]) + abs(px[1] - bg[1]) + abs(px[2] - bg[2])
            if d > thr:
                n += 1
        out.append(n)
    return out


def select_clip(m, node_id):
    """Select a clip the Live way: a click on its title strip (D122's default workspace uses
    Live's clip grammar: a click in the body only sets the insert marker, so the Clip View and
    the clip bar would stay on the previous clip)."""
    n = next((n for n in m.call("ui_get_tree")["nodes"] if n["id"] == node_id), None)
    if n is None:
        return m.call("ui_click", id=node_id)  # scrolls it into view; then title-click it
    x, y, w, h = n["bounds"]
    return m.call("ui_click", x=x + min(w / 2, 40), y=y + 5)


def select_track(m, tid):
    """Select a track by a click on its name (since D117 the header's centre holds the I/O column,
    whose controls take a click aimed at the header's centre)."""
    n = next((n for n in m.call("ui_get_tree")["nodes"] if n["id"] == f"arrangement.track.{tid}.header"), None)
    if n is None:
        return m.call("ui_click", id=f"arrangement.track.{tid}.header")
    x, y, w, h = n["bounds"]
    return m.call("ui_click", x=x + min(54, w / 4), y=y + 10)


def launch_args(binary, home, args=(), env_extra=None):
    """Start 3DAW with extra arguments (--project, --prefs); returns (proc, Mcp, project folder).
    The log is appended to <home>/app.log; the MCP port comes from this launch's log lines."""
    os.makedirs(home, exist_ok=True)
    logp = os.path.join(home, "app.log")
    with open(logp, "a") as f:
        f.write("\n----- launch " + " ".join(args) + "\n")
    start = os.path.getsize(logp)
    log = open(logp, "a")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub")
    env.update(env_extra or {})
    p = subprocess.Popen([os.path.abspath(binary), "--no-audio", "--no-plugin-scan"] + list(args), stdout=log, stderr=subprocess.STDOUT, env=env, cwd=REPO)
    folder = None
    for _ in range(240):
        time.sleep(0.25)
        text = open(logp, errors="replace").read()[start:]
        for line in text.splitlines():
            if line.startswith("3DAW: project "):
                folder = line[len("3DAW: project "):].strip()
        if "MCP server at" in text:
            url = text.split("MCP server at ", 1)[1].split()[0]
            m = Mcp(int(url.rsplit(":", 1)[1].split("/")[0]))
            m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest", "version": "0"}})
            return p, m, folder
        if p.poll() is not None:
            raise RuntimeError("3DAW exited:\n" + text[-4000:])
    p.kill()
    raise RuntimeError("no MCP server line in the log")
