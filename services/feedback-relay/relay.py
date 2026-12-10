#!/usr/bin/env python3
"""3DAW feedback relay (D97/D98): in-app reports -> GitHub issues on JorikChase/3daw.

Standard library only (Python >= 3.9). Runs behind Caddy on 127.0.0.1; see docs/feedback.md.

    POST /3daw/feedback                         JSON report -> {"ok", "id", "issue_url", "issue_number"}
    GET  /3daw/feedback/r/<id>/screenshot.png   public (embedded in the issue)
    GET  /3daw/feedback/r/<id>/<secret>/<file>  private: logs.txt, project.json (unguessable link, D98)
    GET  /3daw/feedback/health                  {"ok": true}

Report (application/json, at most MAX_BODY bytes):
    {"v": 1, "report_id": "<client uuid, makes retries idempotent>", "kind": "bug" | "idea",
     "note": "...", "build": "...", "platform": "...", "panel": "...", "look": "...",
     "screenshot_png": "<base64 PNG>"?, "logs": "..."?, "project": {...}?}
Every optional part may be left out (the user unticked it, D98).

Configuration (environment; on the VPS from /etc/3daw-feedback.env, never from the repo):
    FEEDBACK_GITHUB_TOKEN   fine-grained token, Issues: read+write on the one repo (required to file issues)
    FEEDBACK_REPO           owner/name (default JorikChase/3daw)
    FEEDBACK_PUBLIC_BASE    public URL of this relay (default https://3die.fr/3daw/feedback)
    FEEDBACK_STORE          storage folder (default /var/www/3daw-feedback)
    FEEDBACK_BIND / FEEDBACK_PORT   (default 127.0.0.1 / 3011)
    FEEDBACK_GITHUB_API     (default https://api.github.com; tests point it at a mock)
    FEEDBACK_RATE           "<n>/<seconds>" per client IP (default 5/600)
    FEEDBACK_RATE_DAY       per client IP per day (default 30)
    FEEDBACK_PRIVATE_USER / FEEDBACK_PRIVATE_PASS   optional HTTP basic auth on private files
                            (recommended once the repo is public: issue bodies, and the links in them, are then public)
"""
import base64, hmac, http.server, json, os, re, secrets, sys, threading, time, urllib.error, urllib.request

MAX_BODY = 12 * 1024 * 1024
MAX_SCREENSHOT = 8 * 1024 * 1024  # decoded bytes
MAX_LOGS = 1024 * 1024
MAX_PROJECT = 1024 * 1024
MAX_NOTE = 10_000
MAX_FIELD = 200
KINDS = ("bug", "idea")
ID_RE = re.compile(r"^[A-Za-z0-9_-]{16,64}$")
REPORT_ID_RE = re.compile(r"^[A-Za-z0-9-]{8,64}$")
PRIVATE_FILES = ("logs.txt", "project.json")


# ------------------------------------------------------------------ config


class Config:
    def __init__(self, env=None):
        e = os.environ if env is None else env
        self.token = e.get("FEEDBACK_GITHUB_TOKEN", "")
        self.repo = e.get("FEEDBACK_REPO", "JorikChase/3daw")
        self.public_base = e.get("FEEDBACK_PUBLIC_BASE", "https://3die.fr/3daw/feedback").rstrip("/")
        self.store = e.get("FEEDBACK_STORE", "/var/www/3daw-feedback")
        self.bind = e.get("FEEDBACK_BIND", "127.0.0.1")
        self.port = int(e.get("FEEDBACK_PORT", "3011"))
        self.github_api = e.get("FEEDBACK_GITHUB_API", "https://api.github.com").rstrip("/")
        n, _, per = e.get("FEEDBACK_RATE", "5/600").partition("/")
        self.rate_n, self.rate_per = int(n), float(per or 600)
        self.rate_day = int(e.get("FEEDBACK_RATE_DAY", "30"))
        self.private_user = e.get("FEEDBACK_PRIVATE_USER", "")
        self.private_pass = e.get("FEEDBACK_PRIVATE_PASS", "")


# ------------------------------------------------------------------ redaction (A56)

_HOME_PATTERNS = [
    (re.compile(r"/Users/(?!Shared\b)[^/\s\"'<>:]+"), "/Users/~"),
    (re.compile(r"/home/[^/\s\"'<>:]+"), "/home/~"),
    (re.compile(r"(?i)\b([A-Z]):\\Users\\[^\\\s\"'<>]+"), r"\1:\\Users\\~"),
    (re.compile(r"/private/var/folders/[^\s\"'<>]+"), "/private/var/folders/~"),
    (re.compile(r"(?<!/private)/var/folders/[^\s\"'<>]+"), "/var/folders/~"),
]


def redact(text):
    """Strip home-folder (and per-user temp) paths: /Users/<name> -> /Users/~ (A56)."""
    if not isinstance(text, str):
        return text
    for rx, rep in _HOME_PATTERNS:
        text = rx.sub(rep, text)
    return text


def redact_json(v):
    if isinstance(v, str):
        return redact(v)
    if isinstance(v, list):
        return [redact_json(x) for x in v]
    if isinstance(v, dict):
        return {redact(k): redact_json(x) for k, x in v.items()}
    return v


# ------------------------------------------------------------------ validation


class Invalid(ValueError):
    def __init__(self, msg, status=400):
        super().__init__(msg)
        self.status = status


def _short(v, name, limit=MAX_FIELD):
    if v is None:
        return ""
    if not isinstance(v, str):
        raise Invalid(f"{name} must be a string")
    if len(v) > limit:
        raise Invalid(f"{name} longer than {limit} characters")
    return "".join(ch for ch in v if ch.isprintable() or ch in "\n\t")


def validate(raw):
    """bytes -> dict of clean, redacted fields. Raises Invalid."""
    if len(raw) > MAX_BODY:
        raise Invalid("report too large", 413)
    try:
        r = json.loads(raw)
    except (ValueError, UnicodeDecodeError):
        raise Invalid("body is not JSON")
    if not isinstance(r, dict):
        raise Invalid("report must be a JSON object")
    if r.get("v") != 1:
        raise Invalid("unsupported report version (want v: 1)")
    rid = r.get("report_id")
    if not isinstance(rid, str) or not REPORT_ID_RE.match(rid):
        raise Invalid("report_id must be 8-64 of [A-Za-z0-9-]")
    kind = r.get("kind", "bug")
    if kind not in KINDS:
        raise Invalid(f"kind must be one of {', '.join(KINDS)}")
    note = _short(r.get("note"), "note", MAX_NOTE).strip()
    out = {"report_id": rid, "kind": kind, "note": redact(note)}
    for f in ("build", "platform", "panel", "look"):
        out[f] = redact(_short(r.get(f), f))
    if not note and not r.get("screenshot_png"):
        raise Invalid("a report needs a note or a screenshot")
    shot = r.get("screenshot_png")
    if shot is not None:
        if not isinstance(shot, str):
            raise Invalid("screenshot_png must be base64")
        if len(shot) > MAX_SCREENSHOT * 4 // 3 + 8:
            raise Invalid("screenshot too large", 413)
        try:
            png = base64.b64decode(shot, validate=True)
        except (ValueError, base64.binascii.Error):
            raise Invalid("screenshot_png is not valid base64")
        if png[:8] != b"\x89PNG\r\n\x1a\n":
            raise Invalid("screenshot is not a PNG")
        out["screenshot"] = png
    logs = r.get("logs")
    if logs is not None:
        if not isinstance(logs, str):
            raise Invalid("logs must be a string")
        if len(logs.encode("utf-8", "replace")) > MAX_LOGS:
            logs = logs.encode("utf-8", "replace")[-MAX_LOGS:].decode("utf-8", "ignore")  # keep the newest
        out["logs"] = redact(logs)
    proj = r.get("project")
    if proj is not None:
        if not isinstance(proj, (dict, list)):
            raise Invalid("project must be a JSON object")
        enc = json.dumps(redact_json(proj), indent=1)
        if len(enc) > MAX_PROJECT:
            raise Invalid("project info too large", 413)
        out["project"] = enc
    return out


# ------------------------------------------------------------------ rate limit


class RateLimiter:
    """Per-key sliding windows: `n` per `per` seconds and `day` per 24 h."""

    def __init__(self, n, per, day, clock=time.monotonic):
        self.n, self.per, self.day, self.clock = n, per, day, clock
        self.hits = {}
        self.lock = threading.Lock()

    def allow(self, key):
        now = self.clock()
        with self.lock:
            h = [t for t in self.hits.get(key, []) if now - t < 86400]
            recent = [t for t in h if now - t < self.per]
            if len(recent) >= self.n or len(h) >= self.day:
                self.hits[key] = h
                wait = (recent[0] + self.per - now) if len(recent) >= self.n else (h[0] + 86400 - now)
                return False, max(1, int(wait) + 1)
            h.append(now)
            self.hits[key] = h
            if len(self.hits) > 10000:  # bounded memory
                for k in [k for k, v in self.hits.items() if not v or now - v[-1] > 86400]:
                    del self.hits[k]
            return True, 0


# ------------------------------------------------------------------ storage


class Store:
    def __init__(self, root):
        self.root = root
        os.makedirs(root, mode=0o750, exist_ok=True)
        self.lock = threading.Lock()

    def _index_path(self, report_id):
        return os.path.join(self.root, "_by_report", report_id)

    def lookup(self, report_id):
        try:
            with open(self._index_path(report_id)) as f:
                rid = f.read().strip()
            with open(os.path.join(self.root, rid, "meta.json")) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def save(self, rep):
        rid = secrets.token_urlsafe(12)  # 16 chars, public (screenshot URL)
        secret = secrets.token_urlsafe(32)  # 43 chars, private files only
        d = os.path.join(self.root, rid)
        os.makedirs(d, mode=0o750)
        files = []
        if "screenshot" in rep:
            self._write(os.path.join(d, "screenshot.png"), rep["screenshot"])
            files.append("screenshot.png")
        if "logs" in rep:
            self._write(os.path.join(d, "logs.txt"), rep["logs"].encode())
            files.append("logs.txt")
        if "project" in rep:
            self._write(os.path.join(d, "project.json"), rep["project"].encode())
            files.append("project.json")
        meta = {"id": rid, "secret": secret, "report_id": rep["report_id"], "kind": rep["kind"], "files": files,
                "received": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "issue_url": None, "issue_number": None}
        self.write_meta(meta)
        os.makedirs(os.path.join(self.root, "_by_report"), mode=0o750, exist_ok=True)
        self._write(self._index_path(rep["report_id"]), rid.encode())
        return meta

    def write_meta(self, meta):
        self._write(os.path.join(self.root, meta["id"], "meta.json"), json.dumps(meta, indent=1).encode())

    def meta(self, rid):
        if not ID_RE.match(rid):
            return None
        try:
            with open(os.path.join(self.root, rid, "meta.json")) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def path(self, rid, name):
        return os.path.join(self.root, rid, name)

    @staticmethod
    def _write(path, data):
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o640)
        os.replace(tmp, path)


# ------------------------------------------------------------------ GitHub


class GitHubError(RuntimeError):
    pass


def issue_body(rep, meta, cfg):
    base = f"{cfg.public_base}/r/{meta['id']}"
    L = []
    if rep["note"]:
        L += [rep["note"], ""]
    if "screenshot" in rep:
        L += [f"![screenshot]({base}/screenshot.png)", ""]
    L += ["| | |", "|---|---|"]
    for k in ("build", "platform", "panel", "look"):
        if rep.get(k):
            L.append(f"| {k} | `{rep[k].replace('|', '/').replace('`', '')}` |")
    private = [f for f in meta["files"] if f in PRIVATE_FILES]
    if private:
        L += ["", "**Attachments** (private links, do not share): " + " · ".join(f"[{f}]({base}/{meta['secret']}/{f})" for f in private)]
    L += ["", f"<sub>Sent from 3DAW's Report action (D97). Report `{rep['report_id']}` · relay id `{meta['id']}`. Home-folder paths redacted.</sub>"]
    return "\n".join(L)


def issue_title(rep):
    first = (rep["note"].splitlines() or [""])[0].strip()
    if len(first) > 80:
        first = first[:77].rstrip() + "…"
    return f"[{rep['kind']}] {first or 'Report from the app'}"


def create_issue(cfg, title, body, labels, opener=urllib.request.urlopen):
    if not cfg.token:
        raise GitHubError("no FEEDBACK_GITHUB_TOKEN configured")
    req = urllib.request.Request(
        f"{cfg.github_api}/repos/{cfg.repo}/issues",
        data=json.dumps({"title": title, "body": body, "labels": labels}).encode(),
        method="POST",
        headers={"Authorization": f"Bearer {cfg.token}", "Accept": "application/vnd.github+json",
                 "X-GitHub-Api-Version": "2022-11-28", "Content-Type": "application/json", "User-Agent": "3daw-feedback-relay"})
    try:
        with opener(req, timeout=20) as r:
            v = json.loads(r.read())
    except urllib.error.HTTPError as e:
        detail = e.read()[:300].decode("utf-8", "replace")
        raise GitHubError(f"GitHub answered {e.code}: {detail}")
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise GitHubError(f"GitHub unreachable: {e}")
    if "html_url" not in v:
        raise GitHubError("GitHub answer without html_url")
    return v["html_url"], v.get("number")


# ------------------------------------------------------------------ HTTP


class Relay:
    def __init__(self, cfg, opener=urllib.request.urlopen, clock=time.monotonic):
        self.cfg, self.opener = cfg, opener
        self.store = Store(cfg.store)
        self.limiter = RateLimiter(cfg.rate_n, cfg.rate_per, cfg.rate_day, clock=clock)
        self.file_lock = threading.Lock()

    def submit(self, raw, client_ip):
        """-> (status, json dict, extra headers)."""
        try:
            rep = validate(raw)
        except Invalid as e:
            return e.status, {"ok": False, "error": str(e)}, {}
        with self.file_lock:
            meta = self.store.lookup(rep["report_id"])  # a retry of a report we already have
        if meta and meta.get("issue_url"):
            return 200, {"ok": True, "id": meta["id"], "issue_url": meta["issue_url"], "issue_number": meta["issue_number"], "duplicate": True}, {}
        if not meta:
            ok, wait = self.limiter.allow(client_ip)
            if not ok:
                return 429, {"ok": False, "error": "too many reports from this address; try later", "retry_after": wait}, {"Retry-After": str(wait)}
            with self.file_lock:
                meta = self.store.save(rep)
        try:
            url, number = create_issue(self.cfg, issue_title(rep), issue_body(rep, meta, self.cfg), ["feedback", rep["kind"]], opener=self.opener)
        except GitHubError as e:
            # files are kept; the client's retry with the same report_id files the issue later
            return 502, {"ok": False, "error": "could not file the issue yet; the app will retry", "detail": str(e)[:200], "id": meta["id"]}, {"Retry-After": "300"}
        meta["issue_url"], meta["issue_number"] = url, number
        with self.file_lock:
            self.store.write_meta(meta)
        return 201, {"ok": True, "id": meta["id"], "issue_url": url, "issue_number": number}, {}

    def serve_file(self, parts, auth_header):
        """parts after /r/: [id, 'screenshot.png'] or [id, secret, file]. -> (status, bytes, type)."""
        if len(parts) == 2 and parts[1] == "screenshot.png":
            meta = self.store.meta(parts[0])
            if meta and "screenshot.png" in meta["files"]:
                with open(self.store.path(meta["id"], "screenshot.png"), "rb") as f:
                    return 200, f.read(), "image/png"
        elif len(parts) == 3 and parts[2] in PRIVATE_FILES:
            meta = self.store.meta(parts[0])
            if meta and parts[2] in meta["files"] and hmac.compare_digest(parts[1].encode(), meta["secret"].encode()):
                if self.cfg.private_user and not self._basic_ok(auth_header):
                    return 401, b"authentication required\n", "text/plain"
                with open(self.store.path(meta["id"], parts[2]), "rb") as f:
                    return 200, f.read(), "text/plain; charset=utf-8" if parts[2].endswith(".txt") else "application/json"
        return 404, b"not found\n", "text/plain"

    def _basic_ok(self, h):
        if not h or not h.startswith("Basic "):
            return False
        try:
            user, _, pw = base64.b64decode(h[6:]).decode().partition(":")
        except (ValueError, UnicodeDecodeError):
            return False
        return hmac.compare_digest(user.encode(), self.cfg.private_user.encode()) and hmac.compare_digest(pw.encode(), self.cfg.private_pass.encode())


PREFIX = "/3daw/feedback"


def make_handler(relay):
    class H(http.server.BaseHTTPRequestHandler):
        server_version = "3daw-feedback-relay"
        sys_version = ""

        def client_ip(self):
            # Caddy on the same host sets X-Forwarded-For; trust it only from loopback.
            peer = self.client_address[0]
            xff = self.headers.get("X-Forwarded-For", "")
            if peer in ("127.0.0.1", "::1") and xff:
                return xff.split(",")[-1].strip() or peer
            return peer

        def _send(self, status, body, ctype="application/json", extra=None):
            if isinstance(body, (dict, list)):
                body = (json.dumps(body) + "\n").encode()
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def do_POST(self):
            path = self.path.split("?")[0].rstrip("/")
            if path != PREFIX:
                return self._send(404, {"ok": False, "error": "not found"})
            ctype = self.headers.get("Content-Type", "")
            if not ctype.startswith("application/json"):
                return self._send(415, {"ok": False, "error": "send application/json"})
            try:
                n = int(self.headers.get("Content-Length", ""))
            except ValueError:
                return self._send(411, {"ok": False, "error": "Content-Length required"})
            if n < 0 or n > MAX_BODY:
                return self._send(413, {"ok": False, "error": "report too large"})
            raw = self.rfile.read(n)
            status, body, extra = relay.submit(raw, self.client_ip())
            self._send(status, body, extra=extra)

        def do_GET(self):
            path = self.path.split("?")[0]
            if path in (PREFIX + "/health", PREFIX + "/health/"):
                return self._send(200, {"ok": True, "github": bool(relay.cfg.token)})
            if path.startswith(PREFIX + "/r/"):
                parts = [p for p in path[len(PREFIX) + 3:].split("/") if p]
                status, data, ctype = relay.serve_file(parts, self.headers.get("Authorization"))
                extra = {"WWW-Authenticate": 'Basic realm="3daw-feedback"'} if status == 401 else {}
                if status == 200 and ctype == "image/png":
                    extra["Cache-Control"] = "public, max-age=86400"
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("X-Robots-Tag", "noindex")
                if "Cache-Control" not in extra:
                    self.send_header("Cache-Control", "private, no-store")
                for k, v in extra.items():
                    self.send_header(k, v)
                self.end_headers()
                self.wfile.write(data)
                return
            self._send(404, {"ok": False, "error": "not found"})

        do_HEAD = do_GET

        def log_message(self, fmt, *args):  # no IPs or paths with secrets in the journal
            sys.stderr.write("%s %s\n" % (self.command, self.path.split("/r/")[0]))

    return H


def main():
    cfg = Config()
    relay = Relay(cfg)
    srv = http.server.ThreadingHTTPServer((cfg.bind, cfg.port), make_handler(relay))
    print(f"3daw feedback relay on http://{cfg.bind}:{cfg.port}{PREFIX} -> {cfg.repo} (token {'set' if cfg.token else 'MISSING'}), store {cfg.store}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
