"""3DAW end-to-end harness: launch the real app, drive it over MCP, cap every step, restart on death.

Standard library only (run with `python3 -I`). See docs/testing/e2e.md.

Pieces:
  App       launches `3daw` with an isolated HOME, prefs folder, TMPDIR and project folder, waits
            for its MCP port, kills it on close; `ensure()` relaunches it when it died or hangs.
  Mcp       JSON-RPC over Streamable HTTP; every call's socket timeout is the time left in the
            current step, so nothing can block past the step cap.
  Run       the runner state: current case, steps, checks, attachments; writes report.json/.md.
  Step caps `with run.step("name", cap=s):` — a call that would exceed the cap raises StepTimeout,
            the app is treated as hung (killed + relaunched before the next case).
  Files     `guard_path()` refuses paths outside the run folder and files that are not fully on
            disk (macOS "dataless" cloud placeholders: iCloud Drive, Dropbox/OneDrive File
            Provider), so the suite never triggers a cloud download.
"""
import base64, json, os, shutil, signal, socket, stat, struct, subprocess, sys, time, urllib.error, urllib.request, zlib

PPQ = 705600  # ticks per quarter note (project_get)
SF_DATALESS = 0x40000000  # macOS st_flags bit for cloud placeholders


class StepTimeout(Exception):
    pass


class AppDied(Exception):
    pass


class CheckFailed(AssertionError):
    pass


class ToolError(RuntimeError):
    pass


class Skip(Exception):
    """The case cannot run in this configuration (e.g. needs the audio engine under --no-audio)."""


# ------------------------------------------------------------------ files


def guard_path(path, roots):
    """Only files under one of `roots`, and only when their bytes are on disk."""
    real = os.path.realpath(path)
    if not any(real == r or real.startswith(r.rstrip("/") + "/") for r in (os.path.realpath(x) for x in roots)):
        raise CheckFailed(f"refusing a path outside the run folder: {path}")
    low = real.lower()
    if "/library/mobile documents/" in low or "/library/cloudstorage/" in low:
        raise CheckFailed(f"refusing a cloud-synced path: {path}")
    if os.path.exists(real):
        st = os.stat(real)
        if getattr(st, "st_flags", 0) & SF_DATALESS:
            raise CheckFailed(f"refusing an online-only (dataless) file: {path}")
    return real


# ------------------------------------------------------------------ MCP


class Mcp:
    def __init__(self, port, run):
        self.url, self.run, self.n = f"http://127.0.0.1:{port}/mcp", run, 0

    def rpc(self, method, params=None, timeout=None):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        t = self.run.time_left() if timeout is None else timeout
        if t <= 0:
            raise StepTimeout(f"{method}: step cap reached before the call")
        try:
            raw = urllib.request.urlopen(req, timeout=t).read()
        except (socket.timeout, TimeoutError) as e:
            raise StepTimeout(f"{method}: no answer within {t:.1f} s") from e
        except urllib.error.URLError as e:
            if isinstance(e.reason, (socket.timeout, TimeoutError)):
                raise StepTimeout(f"{method}: no answer within {t:.1f} s") from e
            raise AppDied(f"{method}: {e.reason}") from e
        except (ConnectionError, http_client_errors()) as e:
            raise AppDied(f"{method}: {e}") from e
        v = json.loads(raw)
        if "error" in v:
            raise ToolError(f"{method}: {v['error']}")
        return v["result"]

    def call(self, tool, **args):
        t0 = time.perf_counter()
        r = self.rpc("tools/call", {"name": tool, "arguments": args})
        self.run.note_call(tool, (time.perf_counter() - t0) * 1000)
        if r.get("isError"):
            raise ToolError(f"{tool}: {r['content'][0].get('text', '')}")
        if "structuredContent" in r:
            return r["structuredContent"]
        c = r["content"][0]
        if c.get("type") == "text":
            try:
                return json.loads(c["text"])
            except ValueError:
                return c["text"]
        return c

    def try_call(self, tool, **args):
        """(ok, result_or_error_text): for tools whose failure is itself what we check."""
        try:
            return True, self.call(tool, **args)
        except ToolError as e:
            return False, str(e)

    def screenshot(self, node=None):
        args = {"id": node} if node else {}
        r = self.rpc("tools/call", {"name": "ui_screenshot", "arguments": args})
        if r.get("isError"):
            raise ToolError(f"ui_screenshot: {r['content'][0].get('text', '')}")
        return base64.b64decode(r["content"][0]["data"])


def http_client_errors():
    import http.client
    return http.client.HTTPException


# ------------------------------------------------------------------ app lifecycle


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class App:
    """One 3DAW process with its own HOME/prefs/TMPDIR under `root`."""

    def __init__(self, exe, root, port, size="1440x900", theme="classic", audio=True, launch_cap=60):
        self.exe, self.root, self.port, self.size, self.theme = exe, root, port, size, theme
        self.audio, self.launch_cap = audio, launch_cap
        self.proc, self.launches, self.log_path = None, 0, None

    def start(self):
        self.launches += 1
        home = os.path.join(self.root, "home")
        tmp = os.path.join(self.root, "tmp")
        prefs = os.path.join(self.root, "prefs")
        for d in (home, tmp, prefs):
            os.makedirs(d, exist_ok=True)
        proj = os.path.join(self.root, "projects", f"launch{self.launches}", "Untitled.3daw")
        os.makedirs(os.path.dirname(proj), exist_ok=True)
        env = dict(os.environ, HOME=home, TMPDIR=tmp + "/", CFFIXED_USER_HOME=home)
        # --no-plugin-scan: never scan (= load) the machine's installed plug-ins at launch; a case
        # that needs a plug-in loads that one explicitly (our own CLAP/VST3 builds or Surge, never
        # Celemony/ARA). A scan child loads every plug-in, and some pop modal dialogs.
        args = [self.exe, "--no-plugin-scan", "--port", str(self.port), "--size", self.size, "--theme", self.theme, "--prefs", prefs, "--project", proj]
        if not self.audio:
            args.insert(1, "--no-audio")
        self.log_path = os.path.join(self.root, f"app-{self.launches}.log")
        log = open(self.log_path, "wb")
        # cwd = repo root: design/, fonts (src/ui/deps) and themes resolve like a dev checkout
        self.proc = subprocess.Popen(args, cwd=repo_root(), env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        deadline = time.monotonic() + self.launch_cap
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                raise AppDied(f"3daw exited during launch (code {self.proc.returncode}); see {self.log_path}")
            # The app prints "MCP server at http://127.0.0.1:<port>/mcp"; it falls back to another
            # port when the asked one is still taken (e.g. by the process we just killed).
            printed = self.printed_port()
            if printed:
                try:
                    socket.create_connection(("127.0.0.1", printed), timeout=0.3).close()
                    self.port = printed
                    return
                except OSError:
                    pass
            time.sleep(0.1)
        self.kill()
        raise StepTimeout(f"3daw did not print an open MCP port within {self.launch_cap} s; see {self.log_path}")

    def printed_port(self):
        import re
        try:
            with open(self.log_path, "rb") as f:
                text = f.read().decode("utf-8", "replace")
        except OSError:
            return None
        hits = re.findall(r"MCP server at http://127\.0\.0\.1:(\d+)/mcp", text)
        return int(hits[-1]) if hits else None

    def alive(self):
        return self.proc is not None and self.proc.poll() is None

    def kill(self):
        if self.proc is None:
            return
        if self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)
                self.proc.wait(timeout=5)
            except (subprocess.TimeoutExpired, ProcessLookupError, PermissionError):
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                self.proc.wait(timeout=5)
        self.proc = None

    def log_tail(self, n=25):
        try:
            with open(self.log_path, "rb") as f:
                return b"\n".join(f.read().splitlines()[-n:]).decode("utf-8", "replace")
        except OSError:
            return ""


def repo_root():
    return os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))


# ------------------------------------------------------------------ runner state


class Run:
    def __init__(self, out, default_cap=30.0):
        self.out, self.default_cap = out, default_cap
        self.cases, self.case, self.step_deadline = [], None, None
        self.calls = {}

    # ---- timing
    def time_left(self):
        if self.step_deadline is None:
            return self.default_cap
        return self.step_deadline - time.monotonic()

    def note_call(self, tool, ms):
        c = self.calls.setdefault(tool, [0, 0.0, 0.0])
        c[0] += 1
        c[1] += ms
        c[2] = max(c[2], ms)

    def step(self, name, cap=None):
        return _Step(self, name, cap or self.default_cap)

    # ---- checks
    def check(self, cond, what, detail=None):
        rec = {"check": what, "ok": bool(cond)}
        if detail is not None:
            rec["detail"] = detail
        self.case["checks"].append(rec)
        mark = "ok  " if cond else "FAIL"
        print(f"      {mark} {what}" + (f"  ({detail})" if detail is not None and not cond else ""), flush=True)
        if not cond:
            self.case["failed_checks"] += 1
        return bool(cond)

    def known_issue(self, cond, what, issue, detail=None):
        """A check for behaviour we expect but that is known not to hold yet: recorded (and
        listed under Known issues in the report) without failing the case. Turns into a normal
        pass once it holds."""
        rec = {"check": what, "ok": bool(cond), "known_issue": issue}
        if detail is not None:
            rec["detail"] = detail
        self.case["checks"].append(rec)
        print(f"      {'ok  ' if cond else 'KNOWN'} {what}" + ("" if cond else f"  [{issue}]"), flush=True)
        return bool(cond)

    def require(self, cond, what, detail=None):
        """A check whose failure makes the rest of the case meaningless."""
        if not self.check(cond, what, detail):
            raise CheckFailed(what)

    def attach(self, name, data):
        d = os.path.join(self.out, "artifacts", self.case["name"])
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, name)
        with open(p, "wb") as f:
            f.write(data)
        self.case["artifacts"].append(os.path.relpath(p, self.out))
        return p

    # ---- report
    def write_report(self, meta):
        passed = sum(1 for c in self.cases if c["status"] == "pass")
        skipped = sum(1 for c in self.cases if c["status"] == "skipped")
        rep = {"meta": meta, "summary": {"cases": len(self.cases), "passed": passed, "skipped": skipped, "failed": len(self.cases) - passed - skipped,
                                          "checks": sum(len(c["checks"]) for c in self.cases),
                                          "failed_checks": sum(c["failed_checks"] for c in self.cases),
                                          "known_issues": sum(1 for c in self.cases for k in c["checks"] if k.get("known_issue") and not k["ok"])},
               "cases": self.cases,
               "calls": {k: {"n": v[0], "mean_ms": round(v[1] / v[0], 1), "max_ms": round(v[2], 1)} for k, v in sorted(self.calls.items())}}
        with open(os.path.join(self.out, "report.json"), "w") as f:
            json.dump(rep, f, indent=1, default=lambda o: o.decode("utf-8", "replace") if isinstance(o, bytes) else repr(o))
        L = [f"# 3DAW e2e report", "", f"- build: `{meta.get('build')}`  commit: `{meta.get('commit')}`  started: {meta.get('started')}",
             f"- **{passed}/{len(self.cases)} cases passed**, {skipped} skipped, {rep['summary']['checks'] - rep['summary']['failed_checks']}/{rep['summary']['checks']} checks; app launches: {meta.get('launches')}", "",
             "| case | status | checks | time | note |", "|---|---|---|---|---|"]
        for c in self.cases:
            ok = len(c["checks"]) - c["failed_checks"]
            note = (c.get("error") or "").replace("|", "\\|").replace("\n", " ")[:160]
            L.append(f"| {c['name']} | {'✅ pass' if c['status'] == 'pass' else '⏭ skipped' if c['status'] == 'skipped' else '❌ ' + c['status']} | {ok}/{len(c['checks'])} | {c['seconds']:.1f} s | {note} |")
        L += ["", "## Known issues (recorded, not failing)", ""]
        known = [(c["name"], k) for c in self.cases for k in c["checks"] if k.get("known_issue") and not k["ok"]]
        L += [f"- **{n}** — {k['check']}: {k['known_issue']}" + (f" — `{json.dumps(k['detail'], default=repr)[:200]}`" if "detail" in k else "") for n, k in known] or ["none"]
        L += ["", "## Failed checks", ""]
        any_failed = False
        for c in self.cases:
            for k in c["checks"]:
                if not k["ok"] and not k.get("known_issue"):
                    any_failed = True
                    L.append(f"- **{c['name']}** — {k['check']}" + (f" — `{json.dumps(k['detail'], default=repr)[:300]}`" if "detail" in k else ""))
        if not any_failed:
            L.append("none")
        L += ["", "## Steps over half their cap", ""]
        slow = [(c["name"], s) for c in self.cases for s in c["steps"] if s["seconds"] > s["cap"] / 2]
        L += [f"- {n} / {s['name']}: {s['seconds']:.1f} s of {s['cap']:.0f} s" for n, s in slow] or ["none"]
        L += ["", "## Artifacts", ""]
        for c in self.cases:
            for a in c["artifacts"]:
                L.append(f"- [{a}]({a})")
        with open(os.path.join(self.out, "report.md"), "w") as f:
            f.write("\n".join(L) + "\n")
        return rep


class _Step:
    def __init__(self, run, name, cap):
        self.run, self.name, self.cap = run, name, cap

    def __enter__(self):
        self.t0 = time.monotonic()
        self.outer = self.run.step_deadline
        dl = self.t0 + self.cap
        self.run.step_deadline = dl if self.outer is None else min(dl, self.outer)
        print(f"    · {self.name}", flush=True)
        return self

    def __exit__(self, et, ev, tb):
        dt = time.monotonic() - self.t0
        self.run.step_deadline = self.outer
        self.run.case["steps"].append({"name": self.name, "seconds": round(dt, 2), "cap": self.cap, "error": None if et is None else f"{et.__name__}: {ev}"})
        if et is None and dt > self.cap:
            raise StepTimeout(f"step '{self.name}' took {dt:.1f} s (cap {self.cap} s)")
        return False


# ------------------------------------------------------------------ waiting


def wait_until(run, pred, what, interval=0.1, cap=None):
    """Poll `pred()` until truthy or the step (or `cap`) runs out. Returns the truthy value."""
    end = time.monotonic() + (cap if cap is not None else max(0.0, run.time_left() - 0.5))
    last = None
    while True:
        last = pred()
        if last:
            return last
        if time.monotonic() >= end:
            raise StepTimeout(f"waited for {what}")
        time.sleep(interval)


# ------------------------------------------------------------------ UI tree helpers
# ui_get_tree (schema 3daw.ui-tree/1) is a flat `nodes` list: {id, parent, role, name,
# bounds [x, y, w, h], states {...}, actions [...]}, parents before children.


def nodes(tree):
    return tree.get("nodes", [])


def find(tree, pred):
    if isinstance(pred, str):
        nid = pred
        pred = lambda n: n.get("id") == nid
    for n in nodes(tree):
        if pred(n):
            return n
    return None


def find_all(tree, pred):
    return [n for n in nodes(tree) if pred(n)]


def visible(n):
    if not n:
        return False
    b = n.get("bounds") or [0, 0, 0, 0]
    return n.get("states", {}).get("visible", True) is not False and b[2] > 0 and b[3] > 0


def ids_with_prefix(tree, prefix):
    return [n["id"] for n in nodes(tree) if n.get("id", "").startswith(prefix)]


def visible_ids(tree, prefix=""):
    return [n["id"] for n in nodes(tree) if n.get("id", "").startswith(prefix) and visible(n)]


def state(tree, nid, key, default=None):
    n = find(tree, nid)
    return default if n is None else n.get("states", {}).get(key, default)


# ------------------------------------------------------------------ audio


def write_wav(path, frames, sr=48000):
    """Mono/stereo float frames -> 16-bit PCM WAV."""
    ch = len(frames[0]) if frames and isinstance(frames[0], (tuple, list)) else 1
    data = bytearray()
    for f in frames:
        vals = f if ch > 1 else (f,)
        for v in vals:
            data += struct.pack("<h", max(-32767, min(32767, int(v * 32767))))
    with open(path, "wb") as fh:
        fh.write(b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, ch, sr, sr * ch * 2, ch * 2, 16) + b"data" + struct.pack("<I", len(data)) + data)


def synth(kind, seconds=2.0, sr=48000):
    import math, random
    rnd = random.Random(42)
    n = int(seconds * sr)
    out = []
    for i in range(n):
        t = i / sr
        if kind == "sine":
            v = 0.5 * math.sin(2 * math.pi * 440 * t)
        elif kind == "kick":
            ph = t % 0.5
            v = 0.9 * math.sin(2 * math.pi * (50 + 120 * math.exp(-ph * 30)) * ph) * math.exp(-ph * 8)
        elif kind == "noise":
            v = 0.3 * (rnd.random() * 2 - 1)
        elif kind == "chord":
            v = 0.2 * sum(math.sin(2 * math.pi * f * t) for f in (220, 277.18, 329.63))
        else:
            v = 0.0
        out.append(v)
    return out


def read_wav(path):
    """-> (sample_rate, channels, list of float samples interleaved). PCM16/24/32 and float32."""
    with open(path, "rb") as f:
        d = f.read()
    if d[:4] != b"RIFF" or d[8:12] != b"WAVE":
        raise CheckFailed(f"{path}: not a RIFF/WAVE file")
    i, fmt, data = 12, None, None
    while i + 8 <= len(d):
        cid, n = d[i:i + 4], struct.unpack("<I", d[i + 4:i + 8])[0]
        body = d[i + 8:i + 8 + n]
        if cid == b"fmt ":
            fmt = struct.unpack("<HHIIHH", body[:16])
            if fmt[0] == 0xFFFE and len(body) >= 26:  # WAVE_FORMAT_EXTENSIBLE: subformat tag
                fmt = (struct.unpack("<H", body[24:26])[0],) + fmt[1:]
        elif cid == b"data":
            data = body
        i += 8 + n + (n & 1)
    tag, ch, sr, _, _, bits = fmt
    if tag == 3 and bits == 32:
        s = list(struct.unpack(f"<{len(data) // 4}f", data[: len(data) // 4 * 4]))
    elif tag == 1 and bits == 16:
        s = [x / 32768 for x in struct.unpack(f"<{len(data) // 2}h", data[: len(data) // 2 * 2])]
    elif tag == 1 and bits == 24:
        s = [int.from_bytes(data[k:k + 3], "little", signed=True) / 8388608 for k in range(0, len(data) - 2, 3)]
    elif tag == 1 and bits == 32:
        s = [x / 2147483648 for x in struct.unpack(f"<{len(data) // 4}i", data[: len(data) // 4 * 4])]
    else:
        raise CheckFailed(f"{path}: unsupported WAV format tag {tag}/{bits} bit")
    return sr, ch, s


def peak_db(samples):
    import math
    p = max((abs(x) for x in samples), default=0.0)
    return -999.0 if p <= 0 else 20 * math.log10(p)


def rms_db(samples):
    import math
    if not samples:
        return -999.0
    r = math.sqrt(sum(x * x for x in samples) / len(samples))
    return -999.0 if r <= 0 else 20 * math.log10(r)


# ------------------------------------------------------------------ PNG


def png_decode(data):
    """8-bit RGB/RGBA non-interlaced PNG -> (w, h, bytearray RGBA)."""
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise CheckFailed("not a PNG")
    i, idat, w, h, bpp = 8, b"", 0, 0, 4
    while i < len(data):
        n, typ = struct.unpack(">I4s", data[i:i + 8])
        body = data[i + 8:i + 8 + n]
        if typ == b"IHDR":
            w, h, depth, ctype = struct.unpack(">IIBB", body[:10])
            if depth != 8 or ctype not in (2, 6):
                raise CheckFailed(f"PNG depth {depth} colour type {ctype} not supported")
            bpp = 4 if ctype == 6 else 3
        elif typ == b"IDAT":
            idat += body
        i += 12 + n
    raw = zlib.decompress(idat)
    stride = w * bpp
    out = bytearray(w * h * 4)
    prev = bytearray(stride)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        if f == 1:
            for x in range(bpp, stride):
                line[x] = (line[x] + line[x - bpp]) & 255
        elif f == 2:
            for x in range(stride):
                line[x] = (line[x] + prev[x]) & 255
        elif f == 3:
            for x in range(stride):
                line[x] = (line[x] + ((line[x - bpp] if x >= bpp else 0) + prev[x]) // 2) & 255
        elif f == 4:
            for x in range(stride):
                a = line[x - bpp] if x >= bpp else 0
                b, c = prev[x], (prev[x - bpp] if x >= bpp else 0)
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        if bpp == 4:
            out[y * w * 4:(y + 1) * w * 4] = line
        else:
            o = y * w * 4
            for x in range(w):
                out[o + x * 4:o + x * 4 + 3] = line[x * 3:x * 3 + 3]
                out[o + x * 4 + 3] = 255
        prev = line
    return w, h, out


def png_encode(w, h, rgba):
    raw = b"".join(b"\x00" + bytes(rgba[y * w * 4:(y + 1) * w * 4]) for y in range(h))
    chunk = lambda t, b: struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b) & 0xFFFFFFFF)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")


def downscale(img, k):
    """Box-average k×k blocks (makes goldens small and robust to subpixel text AA)."""
    w, h, px = img
    W, H = w // k, h // k
    out = bytearray(W * H * 4)
    kk = k * k
    for Y in range(H):
        for X in range(W):
            acc = [0, 0, 0, 0]
            for dy in range(k):
                o = ((Y * k + dy) * w + X * k) * 4
                for dx in range(k):
                    for c in range(4):
                        acc[c] += px[o + dx * 4 + c]
            q = (Y * W + X) * 4
            for c in range(4):
                out[q + c] = acc[c] // kk
    return W, H, out


def pixel_diff(a, b, threshold=24, masks=()):
    """Fraction of pixels whose max channel delta exceeds `threshold`, ignoring mask rects
    (x, y, w, h in image px). Returns (fraction, diff image RGBA, worst delta)."""
    wa, ha, pa = a
    wb, hb, pb = b
    if (wa, ha) != (wb, hb):
        return 1.0, None, 255
    diff = bytearray(wa * ha * 4)
    bad, counted, worst = 0, 0, 0
    masked = bytearray(wa * ha)
    for (mx, my, mw, mh) in masks:
        for y in range(max(0, my), min(ha, my + mh)):
            for x in range(max(0, mx), min(wa, mx + mw)):
                masked[y * wa + x] = 1
    for i in range(wa * ha):
        o = i * 4
        if masked[i]:
            diff[o:o + 4] = b"\x30\x30\x60\xff"
            continue
        counted += 1
        d = max(abs(pa[o] - pb[o]), abs(pa[o + 1] - pb[o + 1]), abs(pa[o + 2] - pb[o + 2]))
        worst = max(worst, d)
        if d > threshold:
            bad += 1
            diff[o:o + 4] = b"\xff\x20\x60\xff"
        else:
            g = (pa[o] + pa[o + 1] + pa[o + 2]) // 12
            diff[o:o + 4] = bytes((g, g, g, 255))
    return (bad / counted if counted else 0.0), (wa, ha, diff), worst
