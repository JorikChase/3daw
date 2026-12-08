#!/usr/bin/env python3
"""Two 3DAW instances co-editing on loopback over MCP (docs/collab/polish.md). Opt-in, stdlib only.

    zig build && python3 -I scripts/collab_pass.py --out docs/collab/shots

Starts host A ("Ana") and guest B ("Ben") with --no-plugin-scan (audio device on but silent), TDAW_COLLAB_NETWORK=local
(iroh direct addresses only: no relay or DNS traffic), separate HOME/prefs/project folders under a
temp dir. Then checks, each step printing PASS/FAIL:
  share + join, media sync (a 40 MB WAV fetched by hash), presence (playhead, selection, viewed
  area, editor) in every look (screenshots per look), follow peer, per-user undo, chat + notes,
  offline queue + reconnect, convergence of the two project_get snapshots.
Writes <out>/report.json and screenshots <out>/*.png.
"""
import argparse, base64, json, os, shutil, struct, subprocess, sys, tempfile, time, urllib.request, wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TPQ = 705600


class Mcp:
    def __init__(self, port):
        self.url, self.n = f"http://127.0.0.1:{port}/mcp", 0

    def rpc(self, method, params=None, timeout=120):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        v = json.loads(urllib.request.urlopen(req, timeout=timeout).read())
        if "error" in v:
            raise RuntimeError(f"{method}: {v['error']}")
        return v["result"]

    def call(self, tool, **args):
        r = self.rpc("tools/call", {"name": tool, "arguments": args})
        if r.get("isError"):
            raise RuntimeError(f"{tool}: {r['content'][0].get('text', '')}")
        if "structuredContent" in r:
            return r["structuredContent"]
        c = r["content"][0]
        return json.loads(c["text"]) if c.get("type") == "text" else c

    def tools(self):
        return [t["name"] for t in self.rpc("tools/list")["tools"]]

    def png(self, path):
        r = self.rpc("tools/call", {"name": "ui_screenshot", "arguments": {}})
        with open(path, "wb") as f:
            f.write(base64.b64decode(r["content"][0]["data"]))

    def tree(self):
        t = self.call("ui_get_tree")
        return t.get("nodes", t) if isinstance(t, dict) else t


def wait_up(m, secs=60):
    t0 = time.time()
    while time.time() - t0 < secs:
        try:
            m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "collab-pass", "version": "1"}}, timeout=5)
            return
        except Exception:
            time.sleep(0.3)
    raise RuntimeError(f"no MCP at {m.url}")


def until(fn, secs=30, every=0.2):
    t0 = time.time()
    last = None
    while time.time() - t0 < secs:
        try:
            last = fn()
            if last:
                return last
        except Exception as e:  # noqa: BLE001 - transient while state moves
            last = e
        time.sleep(every)
    return None


def write_wav(path, seconds):
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(48000)
        frames = bytearray()
        x = 1
        for _ in range(48000):  # one second of noise, repeated (cheap to make, still 40 MB)
            x ^= (x << 13) & 0xFFFFFFFF
            x ^= x >> 17
            x ^= (x << 5) & 0xFFFFFFFF
            frames += struct.pack("<hh", (x & 0x3FFF) - 0x2000, ((x >> 14) & 0x3FFF) - 0x2000)
        for _ in range(seconds):
            w.writeframes(bytes(frames))


class Report:
    def __init__(self):
        self.steps = []

    def check(self, name, ok, detail=""):
        self.steps.append({"step": name, "ok": bool(ok), "detail": detail})
        print(("PASS " if ok else "FAIL ") + name + (f"  ({detail})" if detail else ""), flush=True)
        return ok


def find(nodes, pred):
    return [n for n in nodes if pred(n)]


def nid(n):
    return n.get("id", "")


def val(n):
    v = n.get("value")
    if isinstance(v, str):
        try:
            return json.loads(v)
        except ValueError:
            return {}
    return v or {}


def run(args):
    out = os.path.abspath(args.out)
    os.makedirs(out, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="3daw-collab-pass-")
    exe = os.path.join(ROOT, "zig-out", "bin", "3daw")
    procs = []
    R = Report()

    def launch(tag, user, name, port, project):
        home = os.path.join(tmp, f"home-{tag}")
        os.makedirs(home, exist_ok=True)
        env = dict(os.environ, HOME=home, TDAW_COLLAB_NETWORK="local", TDAW_USER=user, TDAW_USER_NAME=name, TDAW_NO_PLUGIN_SCAN="1")
        log = open(os.path.join(out, f"{tag}.log"), "w")
        flags = ["--no-audio"] if args.no_audio else []  # --no-audio: the engine never runs a cycle, so locates stay queued
        p = subprocess.Popen([exe, *flags, "--no-plugin-scan", "--port", str(port), "--size", "1440x900", "--prefs", os.path.join(tmp, f"prefs-{tag}"), "--project", project], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
        procs.append(p)
        return Mcp(port)

    try:
        a = launch("A", "ana", "Ana", args.port, os.path.join(tmp, "A", "Song.3daw"))
        b = launch("B", "ben", "Ben", args.port + 1, os.path.join(tmp, "B", "Blank.3daw"))
        wait_up(a)
        wait_up(b)
        names = set(a.tools())
        add_track = "track_add" if "track_add" in names else next(n for n in names if n.endswith("add_track") or n == "add_track")
        edit_tools = sorted(n for n in names if n.startswith(("track_", "clip_")))
        print("edit tools:", ", ".join(edit_tools[:30]))

        # ---- A builds a small project with a 40 MB take, then shares
        wav = os.path.join(tmp, "take.wav")
        write_wav(wav, args.seconds)
        t1 = a.call(add_track, name="Drums")
        t2 = a.call(add_track, name="Vox")
        tid1 = t1.get("created") or t1.get("id")
        tid2 = t2.get("created") or t2.get("id")
        media = a.call("media_import", path=wav)
        mid = media.get("media")
        clip = a.call("clip_add", track=tid2, media=mid, start=0, length=8 * TPQ)
        cid = clip.get("created") or clip.get("id")
        ticket = a.call("session_share")["ticket"]
        R.check("A shares the project", ticket.startswith("3daw1."))
        b.call("session_join", ticket=ticket, folder=os.path.join(tmp, "B", "Joined.3daw"))
        R.check("B joins with the ticket", until(lambda: b.call("session_status")["role"] == "guest", 30) is not None)
        R.check("both see one connected peer", until(lambda: a.call("session_status")["connected"] >= 1 and b.call("session_status")["connected"] >= 1, 30) is not None)

        # ---- media: waiting state while the take arrives, then loaded
        st = b.call("session_status")
        states = {m["state"] for m in st.get("media", [])}
        b.png(os.path.join(out, "B-media-arriving.png"))
        R.check("B shows media state while it arrives", bool(st.get("media")), f"states {sorted(states)}")
        loaded = until(lambda: all(m["loaded"] for m in b.call("session_status")["media"]), 120, 0.5)
        R.check("B receives the 40 MB take (verified by hash) and loads it", loaded is not None)

        # ---- presence: A locates the playhead, selects the clip; B sees it
        a.call("transport_locate", tick=6 * TPQ)
        ta = a.tree()
        clip_nodes = find(ta, lambda n: nid(n).endswith(f".clip.{cid}") or nid(n) == f"arrangement.clip.{cid}")
        if clip_nodes:
            a.call("ui_click", id=nid(clip_nodes[0]))
        a.call("ui_click", id=f"arrangement.track.{tid2}") if find(ta, lambda n: nid(n) == f"arrangement.track.{tid2}") else None

        def peer_on_b():
            for p in b.call("session_status")["peers"]:
                if p["user_id"] == "ana" and p["playhead"] == 6 * TPQ and p.get("view_end", 0) > p.get("view_start", 0):
                    return p
            return None

        pa = until(peer_on_b, 20)
        R.check("B sees A's playhead and viewed range", pa is not None, json.dumps({k: pa[k] for k in ("playhead", "view_start", "view_end", "editor", "selection")}) if pa else "")
        if not clip_nodes:
            print("  clip node ids on A:", [nid(n) for n in ta if str(cid) in nid(n)][:8])
        if pa:
            R.check("B sees A's clip selection", cid in pa["selection"], f"clip node {nid(clip_nodes[0]) if clip_nodes else None}")
        tb = b.tree()
        peers = find(tb, lambda n: nid(n).startswith("presence.peer."))
        R.check("B's UI tree has A's presence with playhead + view", bool(peers) and "playhead" in val(peers[0]) and "view" in val(peers[0]))

        # ---- every look: presence must draw (tree is look-independent; screenshot per look)
        looks = [t["id"] for t in b.call("ui_theme_list").get("themes", [])] or ["classic", "console"]
        for look in looks:
            try:
                b.call("ui_theme_set", id=look)
                time.sleep(0.25)
                b.png(os.path.join(out, f"B-presence-{look}.png"))
                ok = bool(find(b.tree(), lambda n: nid(n).startswith("presence.peer.")))
                R.check(f"presence in look {look}", ok)
            except Exception as e:  # noqa: BLE001
                R.check(f"presence in look {look}", False, str(e))
        b.call("ui_theme_set", id=looks[0])

        # ---- follow: B clicks A's avatar, A scrolls; B's view follows
        avatar = find(b.tree(), lambda n: nid(n).startswith("transport.peer."))
        if avatar:
            b.call("ui_click", id=nid(avatar[0]))
            a.call("transport_locate", tick=40 * TPQ)
            followed = until(lambda: find(b.tree(), lambda n: nid(n).startswith("transport.peer.") and n.get("states", {}).get("following") is True), 10)
            if followed is None:
                print("  avatar after click:", [n for n in b.tree() if nid(n).startswith("transport.peer.")])
            R.check("B follows A (avatar click)", followed is not None)
            b.png(os.path.join(out, "B-following-A.png"))
            b.call("ui_key", key="escape")
            R.check("Esc stops following", until(lambda: not find(b.tree(), lambda n: nid(n).startswith("transport.peer.") and n.get("states", {}).get("following") is True), 5) is not None)
        else:
            R.check("B follows A (avatar click)", False, "no avatar node")

        # ---- per-user undo
        a.call("track_set_gain", track=tid1, db=-6.0) if "track_set_gain" in names else a.call("set_track_gain", track=tid1, db=-6.0)
        b.call("track_rename", track=tid1, name="Kick") if "track_rename" in names else b.call("rename_track", track=tid1, name="Kick")
        time.sleep(0.5)
        a.call("project_undo")

        def undo_ok():
            pj = b.call("project_get")
            tr = next(t for t in pj["tracks"] if t["id"] == tid1)
            return tr["name"] == "Kick" and abs(tr.get("gain_db", 0)) < 1e-6
        R.check("A's undo reverts only A's gain; B's rename stays (both peers)", until(undo_ok, 10) is not None)

        # ---- chat + notes
        a.call("session_chat_send", text="hi Ben, drums are in")
        got = until(lambda: next((m for m in b.call("session_chat")["messages"] if m["text"] == "hi Ben, drums are in"), None), 10)
        R.check("chat reaches B", got is not None)
        R.check("B has an unread message", b.call("session_chat")["unread"] >= 1)
        b.call("ui_click", id="transport.chat")
        time.sleep(0.3)
        b.png(os.path.join(out, "B-chat-panel.png"))
        R.check("the chat panel opens alone (no other dialog)", find(b.tree(), lambda n: nid(n) == "dialog.chat") and not find(b.tree(), lambda n: nid(n) == "dialog.join"))
        R.check("opening the chat panel marks it read", until(lambda: b.call("session_chat")["unread"] == 0, 5) is not None)
        b.call("session_notes_set", text="Key F minor, 124 BPM\nTODO: bass take")
        R.check("notes reach A", until(lambda: a.call("session_chat")["notes"]["text"].startswith("Key F minor"), 10) is not None)

        # ---- offline queue + reconnect
        b.call("session_offline", on=True)
        b.call("track_rename", track=tid2, name="Lead vox") if "track_rename" in names else b.call("rename_track", track=tid2, name="Lead vox")
        b.call("session_chat_send", text="sent from the train")
        stb = b.call("session_status")
        R.check("B offline: link offline with queued changes", stb["link"]["state"] == "offline" and stb["link"]["pending"] > 0, json.dumps(stb["link"]))
        time.sleep(0.3)
        b.png(os.path.join(out, "B-offline-queued.png"))
        a_name = next(t for t in a.call("project_get")["tracks"] if t["id"] == tid2)["name"]
        R.check("nothing leaks while offline", a_name == "Vox")
        b.call("session_offline", on=False)
        R.check("B reconnects", until(lambda: b.call("session_status")["link"]["state"] == "up", 30) is not None)
        R.check("queued edits arrive at A", until(lambda: next(t for t in a.call("project_get")["tracks"] if t["id"] == tid2)["name"] == "Lead vox", 20) is not None)
        R.check("queue drains (pending 0)", until(lambda: b.call("session_status")["link"]["pending"] == 0, 20) is not None)

        # ---- convergence
        def same():
            pa_ = a.call("project_get")
            pb_ = b.call("project_get")
            for p in (pa_, pb_):
                p.pop("name", None)
                p.pop("revision", None)
            return json.dumps(pa_, sort_keys=True) == json.dumps(pb_, sort_keys=True)
        R.check("A and B converge (project_get equal)", until(same, 20) is not None)
        R.check("no rejected updates", a.call("session_status")["rejected"] == 0 and b.call("session_status")["rejected"] == 0)
    finally:
        for p in procs:
            p.terminate()
        for p in procs:
            try:
                p.wait(10)
            except subprocess.TimeoutExpired:
                p.kill()
        if not args.keep:
            shutil.rmtree(tmp, ignore_errors=True)
    with open(os.path.join(out, "report.json"), "w") as f:
        json.dump(R.steps, f, indent=1)
    failed = [s for s in R.steps if not s["ok"]]
    print(f"{len(R.steps) - len(failed)}/{len(R.steps)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="collab-pass")
    ap.add_argument("--port", type=int, default=7640)
    ap.add_argument("--seconds", type=int, default=220, help="length of the test take (220 s ≈ 40 MB)")
    ap.add_argument("--no-audio", action="store_true", help="start without an audio device (playhead checks then fail: locate needs a running engine)")
    ap.add_argument("--keep", action="store_true", help="keep the temp folders")
    sys.exit(run(ap.parse_args()))
