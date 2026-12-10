#!/usr/bin/env python3
"""Unit tests for the feedback relay: validation, redaction, rate limit, storage + private links,
and issue creation against a mocked GitHub API (a local HTTP server). Standard library only:

    python3 -I services/feedback-relay/test_relay.py
"""
import base64, http.server, json, os, sys, tempfile, threading, unittest, urllib.error, urllib.request

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import relay as R  # noqa: E402

PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 64


def report(**kw):
    r = {"v": 1, "report_id": "abcd1234-0000-4000-8000-000000000001", "kind": "bug", "note": "Crash when I open the mixer",
         "build": "807b50d-20261208", "platform": "macOS 26.6 arm64", "panel": "arrangement", "look": "classic",
         "screenshot_png": base64.b64encode(PNG).decode(), "logs": "info: opened /Users/jorik/Music/set.3daw\n",
         "project": {"tracks": [{"name": "Kick", "devices": ["eq"]}], "path": "/Users/jorik/Music/set.3daw"}}
    r.update(kw)
    return {k: v for k, v in r.items() if v is not None}


def body(r):
    return json.dumps(r).encode()


class MockGitHub:
    """Records issue requests; answers 201 (or `fail` status) like api.github.com."""

    def __init__(self):
        self.requests, self.fail, self.n = [], None, 0
        mock = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                mock.requests.append({"path": self.path, "auth": self.headers.get("Authorization"), "api": self.headers.get("X-GitHub-Api-Version"), "json": data})
                if mock.fail:
                    out, code = {"message": "Bad credentials"}, mock.fail
                else:
                    mock.n += 1
                    out, code = {"number": mock.n, "html_url": f"https://github.com/JorikChase/3daw/issues/{mock.n}"}, 201
                b = json.dumps(out).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def log_message(self, *a):
                pass

        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class RelayServer:
    def __init__(self, gh, **env):
        self.dir = tempfile.mkdtemp(prefix="relay-test-")
        e = {"FEEDBACK_GITHUB_TOKEN": "test-token", "FEEDBACK_GITHUB_API": gh.url, "FEEDBACK_STORE": self.dir,
             "FEEDBACK_PUBLIC_BASE": "https://3die.fr/3daw/feedback", "FEEDBACK_RATE": "3/600", "FEEDBACK_RATE_DAY": "5"}
        e.update(env)
        self.relay = R.Relay(R.Config(e))
        handler = R.make_handler(self.relay)
        handler.log_message = lambda *a: None
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}{R.PREFIX}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def post(self, data, ctype="application/json", headers=None):
        h = {"Content-Type": ctype}
        h.update(headers or {})
        req = urllib.request.Request(self.url, data=data, method="POST", headers=h)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, json.loads(r.read()), dict(r.headers)
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read() or b"{}"), dict(e.headers)

    def get(self, path, headers=None):
        req = urllib.request.Request(self.url + path, headers=headers or {})
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status, r.read(), dict(r.headers)
        except urllib.error.HTTPError as e:
            return e.code, e.read(), dict(e.headers)

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class RedactionTest(unittest.TestCase):
    def test_home_paths(self):
        self.assertEqual(R.redact("/Users/jorik/Music/a.wav"), "/Users/~/Music/a.wav")
        self.assertEqual(R.redact("open /home/iori/x and /Users/Jane Doe"), "open /home/~/x and /Users/~ Doe")
        self.assertEqual(R.redact(r"C:\Users\jorik\Desktop\a.wav"), r"C:\Users\~\Desktop\a.wav")
        self.assertEqual(R.redact("/var/folders/xb/fpcx/T/3daw/s.3daw ok"), "/var/folders/~ ok")
        self.assertEqual(R.redact("/private/var/folders/xb/abc/T/x"), "/private/var/folders/~")
        self.assertEqual(R.redact("/Users/Shared/Sounds"), "/Users/Shared/Sounds")
        self.assertEqual(R.redact("/Library/Audio/Plug-Ins"), "/Library/Audio/Plug-Ins")

    def test_json_keys_and_values(self):
        v = R.redact_json({"/Users/a/k": ["/home/b/c", 3, {"p": "/Users/c/d"}]})
        self.assertEqual(v, {"/Users/~/k": ["/home/~/c", 3, {"p": "/Users/~/d"}]})


class ValidationTest(unittest.TestCase):
    def ok(self, **kw):
        return R.validate(body(report(**kw)))

    def bad(self, raw, status=400):
        with self.assertRaises(R.Invalid) as c:
            R.validate(raw if isinstance(raw, bytes) else body(raw))
        self.assertEqual(c.exception.status, status)
        return str(c.exception)

    def test_full_report(self):
        r = self.ok()
        self.assertEqual(r["kind"], "bug")
        self.assertEqual(r["screenshot"], PNG)
        self.assertIn("/Users/~/Music", r["logs"])
        self.assertNotIn("jorik", r["project"])

    def test_everything_unticked_but_note(self):
        r = self.ok(screenshot_png=None, logs=None, project=None, build=None, panel=None, look=None)
        self.assertNotIn("screenshot", r)
        self.assertNotIn("logs", r)
        self.assertEqual(r["build"], "")

    def test_rejects(self):
        self.bad(b"not json")
        self.bad(b"[1,2]")
        self.bad(report(v=2))
        self.bad(report(report_id="x"))
        self.bad(report(report_id="../../etc/passwd"))
        self.bad(report(kind="rant"))
        self.bad(report(note="", screenshot_png=None))
        self.bad(report(screenshot_png="%%%"))
        self.bad(report(screenshot_png=base64.b64encode(b"GIF89a....").decode()))
        self.bad(report(note=123))
        self.bad(report(panel="x" * 500))
        self.bad(report(project="a string"))

    def test_size_caps(self):
        self.bad(b"{" + b" " * (R.MAX_BODY + 1), 413)
        self.bad(report(screenshot_png=base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"0" * (R.MAX_SCREENSHOT + 10)).decode()), 413)
        r = self.ok(logs="x" * (R.MAX_LOGS + 5000) + "END")
        self.assertTrue(r["logs"].endswith("END"))  # the newest part is kept
        self.assertLessEqual(len(r["logs"]), R.MAX_LOGS)

    def test_note_controls_stripped(self):
        r = self.ok(note="hi\x00\x07 there\nline 2")
        self.assertEqual(r["note"], "hi there\nline 2")


class RateLimitTest(unittest.TestCase):
    def test_window_and_day(self):
        t = [0.0]
        rl = R.RateLimiter(2, 60, 3, clock=lambda: t[0])
        self.assertTrue(rl.allow("a")[0])
        self.assertTrue(rl.allow("a")[0])
        ok, wait = rl.allow("a")
        self.assertFalse(ok)
        self.assertTrue(0 < wait <= 61)
        self.assertTrue(rl.allow("b")[0])  # per key
        t[0] = 61
        self.assertTrue(rl.allow("a")[0])
        t[0] = 200
        self.assertFalse(rl.allow("a")[0])  # 3 per day used
        t[0] = 86500
        self.assertTrue(rl.allow("a")[0])


class RelayHttpTest(unittest.TestCase):
    def setUp(self):
        self.gh = MockGitHub()
        self.rs = RelayServer(self.gh)

    def tearDown(self):
        self.rs.close()
        self.gh.close()

    def test_files_issue_with_redacted_body_and_links(self):
        st, v, _ = self.rs.post(body(report()))
        self.assertEqual(st, 201, v)
        self.assertTrue(v["issue_url"].startswith("https://github.com/JorikChase/3daw/issues/"))
        req = self.gh.requests[-1]
        self.assertEqual(req["path"], "/repos/JorikChase/3daw/issues")
        self.assertEqual(req["auth"], "Bearer test-token")
        self.assertEqual(req["api"], "2022-11-28")
        j = req["json"]
        self.assertEqual(j["labels"], ["feedback", "bug"])
        self.assertEqual(j["title"], "[bug] Crash when I open the mixer")
        self.assertIn(f"https://3die.fr/3daw/feedback/r/{v['id']}/screenshot.png", j["body"])
        self.assertNotIn("jorik", j["body"].lower())
        meta = json.load(open(os.path.join(self.rs.dir, v["id"], "meta.json")))
        self.assertIn(f"/r/{v['id']}/{meta['secret']}/logs.txt", j["body"])
        self.assertIn(f"/r/{v['id']}/{meta['secret']}/project.json", j["body"])

    def test_public_screenshot_private_attachments(self):
        st, v, _ = self.rs.post(body(report()))
        rid = v["id"]
        secret = json.load(open(os.path.join(self.rs.dir, rid, "meta.json")))["secret"]
        st, data, h = self.rs.get(f"/r/{rid}/screenshot.png")
        self.assertEqual((st, data, h["Content-Type"]), (200, PNG, "image/png"))
        st, data, _ = self.rs.get(f"/r/{rid}/{secret}/logs.txt")
        self.assertEqual(st, 200)
        self.assertIn(b"/Users/~/Music", data)
        self.assertNotIn(b"jorik", data)
        self.assertEqual(self.rs.get(f"/r/{rid}/{secret}/project.json")[0], 200)
        # wrong or missing secret, unknown file, traversal: all 404
        self.assertEqual(self.rs.get(f"/r/{rid}/logs.txt")[0], 404)
        self.assertEqual(self.rs.get(f"/r/{rid}/{secret[:-1]}x/logs.txt")[0], 404)
        self.assertEqual(self.rs.get(f"/r/{rid}/{secret}/meta.json")[0], 404)
        self.assertEqual(self.rs.get(f"/r/../{rid}/screenshot.png")[0], 404)
        self.assertEqual(self.rs.get("/r/_by_report/screenshot.png")[0], 404)

    def test_retry_is_idempotent(self):
        a = self.rs.post(body(report()))[1]
        b = self.rs.post(body(report()))[1]
        self.assertEqual(a["issue_url"], b["issue_url"])
        self.assertTrue(b.get("duplicate"))
        self.assertEqual(len(self.gh.requests), 1)

    def test_github_down_then_retry_files_once(self):
        self.gh.fail = 503
        st, v, h = self.rs.post(body(report()))
        self.assertEqual(st, 502)
        self.assertEqual(h.get("Retry-After"), "300")
        self.gh.fail = None
        st, v2, _ = self.rs.post(body(report()))
        self.assertEqual(st, 201)
        self.assertEqual(v["id"], v2["id"])  # same stored files, one issue
        self.assertEqual(self.gh.n, 1)

    def test_rate_limit_per_ip(self):
        codes = [self.rs.post(body(report(report_id=f"rate-test-{i:04d}")))[0] for i in range(4)]
        self.assertEqual(codes, [201, 201, 201, 429])
        st, v, h = self.rs.post(body(report(report_id="rate-test-9999")))
        self.assertEqual(st, 429)
        self.assertIn("Retry-After", h)
        # a different client behind Caddy (X-Forwarded-For from loopback) has its own budget
        st, _, _ = self.rs.post(body(report(report_id="rate-other-0001")), headers={"X-Forwarded-For": "203.0.113.9"})
        self.assertEqual(st, 201)

    def test_bad_requests(self):
        self.assertEqual(self.rs.post(b"{}", ctype="text/plain")[0], 415)
        self.assertEqual(self.rs.post(body(report(kind="nope")))[0], 400)
        self.assertEqual(self.rs.get("/health")[0], 200)
        self.assertEqual(len(self.gh.requests), 0)

    def test_no_token_is_502_not_crash(self):
        rs = RelayServer(self.gh, FEEDBACK_GITHUB_TOKEN="")
        try:
            st, v, _ = rs.post(body(report()))
            self.assertEqual(st, 502)
            self.assertIn("could not file", v["error"])
        finally:
            rs.close()

    def test_optional_basic_auth_on_private_files(self):
        rs = RelayServer(self.gh, FEEDBACK_PRIVATE_USER="jorik", FEEDBACK_PRIVATE_PASS="pw")
        try:
            v = rs.post(body(report()))[1]
            secret = json.load(open(os.path.join(rs.dir, v["id"], "meta.json")))["secret"]
            self.assertEqual(rs.get(f"/r/{v['id']}/{secret}/logs.txt")[0], 401)
            auth = "Basic " + base64.b64encode(b"jorik:pw").decode()
            self.assertEqual(rs.get(f"/r/{v['id']}/{secret}/logs.txt", {"Authorization": auth})[0], 200)
            self.assertEqual(rs.get(f"/r/{v['id']}/screenshot.png")[0], 200)  # stays public
        finally:
            rs.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
