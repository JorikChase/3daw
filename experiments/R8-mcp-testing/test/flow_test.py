#!/usr/bin/env python3
"""R8 end-to-end test: drive the 3DAW stub over MCP like an external agent would.

Usage: python3 -I flow_test.py <path/to/r8-mcp> <path/to/design/tokens.json>

Stdlib only. Starts the binary on a free port, reads the 0600 discovery file
for url + token, then runs a scripted user flow and checks:
  * security: no token -> 401, foreign Origin -> 403, wrong Host -> 403
  * protocol: 2026-07-28 server/discover + legacy 2025-11-25 initialize
  * get_ui_tree schema, stable ids
  * click feedback lands in the click frame (tokens rule: "within one frame")
  * panel animation measured duration == motion.duration.base (+ <= 2 frames)
  * interrupting an animation never blocks input
  * reduced motion turns durations to 0
  * screenshot is a valid PNG whose pixels follow the UI change
"""
import base64, http.client, json, os, socket, stat, struct, subprocess, sys, tempfile, time, zlib

EXE, TOKENS = sys.argv[1], sys.argv[2]
tokens = json.load(open(TOKENS))
DUR = {k: v["value"] for k, v in tokens["motion"]["duration"].items()}
FRAME_MS = 1000 / 120
TOL_MS = 2 * FRAME_MS + 2  # frame quantisation + scheduler jitter

failures, passes = [], 0


def check(cond, what):
    global passes
    if cond:
        passes += 1
        print(f"  ok   {what}")
    else:
        failures.append(what)
        print(f"  FAIL {what}")


def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p


class Client:
    def __init__(self, port, token, version="2026-07-28"):
        self.port, self.token, self.version, self.id = port, token, version, 0

    def raw(self, method, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        h = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        h.update(headers or {})
        c.request(method, "/mcp", body=body, headers=h)
        r = c.getresponse(); data = r.read(); c.close()
        return r.status, data

    def rpc(self, method, params=None, extra_headers=None):
        self.id += 1
        msg = {"jsonrpc": "2.0", "id": self.id, "method": method}
        p = dict(params or {})
        if self.version == "2026-07-28":
            p["_meta"] = {"io.modelcontextprotocol/protocolVersion": self.version}
        if p:
            msg["params"] = p
        h = {"Authorization": f"Bearer {self.token}", "MCP-Protocol-Version": self.version, "Mcp-Method": method}
        if method in ("tools/call", "resources/read"):
            h["Mcp-Name"] = (params or {}).get("name") or (params or {}).get("uri", "")
        h.update(extra_headers or {})
        t0 = time.perf_counter()
        status, data = self.raw("POST", json.dumps(msg), h)
        self.last_rtt_ms = (time.perf_counter() - t0) * 1000
        assert status == 200, (status, data)
        resp = json.loads(data)
        if "error" in resp:
            raise RuntimeError(resp["error"])
        return resp["result"]

    def tool(self, name, **args):
        r = self.rpc("tools/call", {"name": name, "arguments": args})
        if r.get("isError"):
            raise RuntimeError(r["content"][0]["text"])
        return r.get("structuredContent", r)


def find(node, nid):
    if node["id"] == nid:
        return node
    for c in node["children"]:
        f = find(c, nid)
        if f:
            return f
    return None


def png_pixel(png, x, y):
    """Decode our (stored-deflate, filter 0, RGBA) PNG enough to read one pixel."""
    assert png[:8] == b"\x89PNG\r\n\x1a\n"
    pos, idat, w = 8, b"", None
    while pos < len(png):
        (n,) = struct.unpack(">I", png[pos:pos + 4]); tag = png[pos + 4:pos + 8]; body = png[pos + 8:pos + 8 + n]
        if zlib.crc32(tag + body) != struct.unpack(">I", png[pos + 8 + n:pos + 12 + n])[0]:
            raise ValueError("bad crc")
        if tag == b"IHDR":
            w, h = struct.unpack(">II", body[:8])
        elif tag == b"IDAT":
            idat += body
        pos += 12 + n
    raw = zlib.decompress(idat)
    row = w * 4 + 1
    o = y * row + 1 + x * 4
    return tuple(raw[o:o + 3]), (w, h)


def hexrgb(name):
    v = tokens["themes"]["dark"]["color"][name]["value"]
    return tuple(int(v[i:i + 2], 16) for i in (1, 3, 5))


def main():
    port = free_port()
    tmp = tempfile.mkdtemp(prefix="r8-")
    disc_path = os.path.join(tmp, "mcp.json")
    proc = subprocess.Popen([EXE, "--port", str(port), "--tokens", TOKENS, "--discovery", disc_path],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        for _ in range(200):
            if os.path.exists(disc_path):
                try:
                    socket.create_connection(("127.0.0.1", port), timeout=0.2).close(); break
                except OSError:
                    pass
            time.sleep(0.02)
        disc = json.load(open(disc_path))
        token = disc["token"]

        print("security")
        check(stat.S_IMODE(os.stat(disc_path).st_mode) == 0o600, "discovery file is 0600")
        c = Client(port, token)
        st, _ = c.raw("POST", '{"jsonrpc":"2.0","id":1,"method":"server/discover"}')
        check(st == 401, f"no token -> 401 (got {st})")
        st, _ = c.raw("POST", '{"jsonrpc":"2.0","id":1,"method":"server/discover"}',
                      {"Authorization": f"Bearer {token}", "Origin": "http://evil.example"})
        check(st == 403, f"foreign Origin -> 403 (got {st})")
        st, _ = c.raw("POST", '{"jsonrpc":"2.0","id":1,"method":"server/discover"}',
                      {"Authorization": f"Bearer {token}", "Host": f"evil.example:{port}"})
        check(st == 403, f"rebinding Host -> 403 (got {st})")
        st, _ = c.raw("GET", None, {"Authorization": f"Bearer {token}"})
        check(st == 405, f"GET -> 405 (got {st})")
        st, _ = c.raw("POST", '{"jsonrpc":"2.0","id":1,"method":"tools/list"}',
                      {"Authorization": f"Bearer {token}", "Mcp-Method": "tools/call"})
        check(st == 400, f"Mcp-Method mismatch -> 400 (got {st})")

        print("protocol")
        d = c.rpc("server/discover")
        check("2026-07-28" in d["supportedVersions"], "server/discover lists 2026-07-28")
        legacy = Client(port, token, version="2025-11-25")
        init = legacy.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
                                         "clientInfo": {"name": "r8-test", "version": "0"}})
        check(init["protocolVersion"] == "2025-11-25", "legacy initialize negotiates 2025-11-25")
        tools = [t["name"] for t in c.rpc("tools/list")["tools"]]
        check({"get_ui_tree", "click", "screenshot"} <= set(tools), f"tools/list: {tools}")
        res = c.rpc("resources/read", {"uri": "design://tokens"})
        check(json.loads(res["contents"][0]["text"])["motion"]["duration"]["base"]["value"] == DUR["base"],
              "design://tokens resource is the same token file")

        print("ui tree")
        tree = c.tool("get_ui_tree")
        check(tree["schema"] == "3daw.ui-tree/0.1", "schema tag")
        ids = []
        def walk(n):
            ids.append(n["id"]); [walk(ch) for ch in n["children"]]
        walk(tree["root"])
        check(len(ids) == len(set(ids)), f"{len(ids)} node ids, all unique")
        b = find(tree["root"], "browser")
        check(b["bounds"]["w"] == 160 and b["states"]["visible"], "browser open, 160 px")
        tree2 = c.tool("get_ui_tree")
        ids2 = []
        def walk2(n):
            ids2.append(n["id"]); [walk2(ch) for ch in n["children"]]
        walk2(tree2["root"])
        check(ids == ids2 and tree2["frame"] > tree["frame"], "ids stable across frames")

        print("flow: play, hide browser, check motion against tokens")
        rtts = []
        for _ in range(20):
            c.tool("get_ui_tree"); rtts.append(c.last_rtt_ms)
        rtts.sort()
        print(f"       get_ui_tree round trip: p50 {rtts[10]:.1f} ms, max {rtts[-1]:.1f} ms")
        check(rtts[10] < 3 * FRAME_MS, "get_ui_tree p50 under 3 frames")

        r = c.tool("click", id="transport.play")
        check(r["hit"] == "transport.play", "click hits transport.play")
        check(r["feedback_frame"] == r["frame"], "input feedback lands in the click frame")
        play = find(c.tool("get_ui_tree")["root"], "transport.play")
        check(play["states"]["checked"] is True, "play is checked")

        shot = c.rpc("tools/call", {"name": "screenshot", "arguments": {}})["content"][0]
        check(shot["type"] == "image" and shot["mimeType"] == "image/png", "screenshot is image/png content")
        pngb = base64.b64decode(shot["data"])
        px, size = png_pixel(pngb, 30, 16)
        check(size == (640, 400), f"screenshot size {size}")
        check(px == hexrgb("state.play"), f"play button pixel uses token state.play {px}")
        px_browser_before, _ = png_pixel(pngb, 80, 250)

        log0 = len(c.tool("get_motion_log")["entries"])
        c.tool("click", id="view.toggle_browser")
        # The tree reflects the last rendered frame; exit easing starts slowly, so poll a few frames.
        mid = 160
        for _ in range(12):
            mid = find(c.tool("get_ui_tree")["root"], "browser")["bounds"]["w"]
            if mid < 159:
                break
        check(0 < mid < 160, f"browser mid-animation width {mid:.1f}")
        idle = c.tool("wait_for_idle", timeout_ms=2000)
        check(idle["idle"], "wait_for_idle returns idle")
        e = c.tool("get_motion_log", since=log0)["entries"][-1]
        check(e["node"] == "browser" and e["duration_token"] == "base" and e["easing_token"] == "exit",
              "browser hide uses motion.duration.base + easing.exit")
        m, want = e["measured_ms"], DUR["base"]
        print(f"       measured {m:.1f} ms vs token {want} ms (tolerance +{TOL_MS:.1f})")
        check(want <= m <= want + TOL_MS, "measured duration matches token")
        b = find(c.tool("get_ui_tree")["root"], "browser")
        check(not b["states"]["visible"], "browser hidden")
        shot = base64.b64decode(c.rpc("tools/call", {"name": "screenshot", "arguments": {}})["content"][0]["data"])
        px_after, _ = png_pixel(shot, 80, 250)
        check(px_browser_before == hexrgb("surface.panel") and px_after == hexrgb("surface.inset"),
              "pixels at (80,250): browser panel -> arrangement")

        print("flow: interrupt + reduced motion")
        n0 = len(c.tool("get_motion_log")["entries"])
        c.tool("click", id="view.toggle_detail")
        r = c.tool("click", id="transport.record")  # during the animation
        check(r["hit"] == "transport.record" and r["feedback_frame"] == r["frame"],
              "input during animation is not blocked")
        c.tool("click", id="view.toggle_detail")  # reverse mid-flight
        c.tool("wait_for_idle")
        ent = c.tool("get_motion_log", since=n0)["entries"]
        check(len(ent) == 2 and ent[0]["interrupted"] and ent[1]["from"] == ent[0]["to"] or
              (len(ent) == 2 and ent[0]["interrupted"] and 0 < ent[1]["from"] <= 100),
              "reversal starts from the current value")
        c.tool("set_reduced_motion", on=True)
        n1 = len(c.tool("get_motion_log")["entries"])
        c.tool("click", id="view.toggle_browser")
        c.tool("wait_for_idle")
        e = c.tool("get_motion_log", since=n1)["entries"][-1]
        check(e["declared_ms"] == 0 and e["measured_ms"] <= FRAME_MS + 2, f"reduced motion: {e['measured_ms']:.1f} ms")

        print("errors")
        r = c.rpc("tools/call", {"name": "click", "arguments": {"id": "no.such.node"}})
        check(r["isError"] is True, "unknown node -> isError result, not a protocol error")
    finally:
        proc.terminate(); proc.wait()

    print(f"\n{passes} passed, {len(failures)} failed")
    sys.exit(1 if failures else 0)


main()
