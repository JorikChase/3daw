#!/usr/bin/env python3
"""Theme screenshots over MCP (docs/theme/README.md).

Drives a running 3DAW (`zig build run -- --no-audio --theme console --port 7491`), builds a small
demo song (five tracks of synthesised audio, every built-in tool on the 'Vox' track), then saves
`ui_screenshot` PNGs of the workspace and of each tool editor (the device area dragged tall, as a
full editor area) into OUT (default docs/theme/<theme>/).

    python3 -I scripts/theme_shots.py --port 7491 --theme console [--out docs/theme/console]

Standard library only. PNGs are re-encoded with macOS `sips` (the app's PNGs are uncompressed).
"""
import argparse, base64, json, math, os, random, struct, subprocess, sys, tempfile, time, urllib.request, wave

Q = 705600  # ticks per quarter note


class Mcp:
    def __init__(self, port):
        self.url = f"http://127.0.0.1:{port}/mcp"
        self.n = 0

    def rpc(self, method, params):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        with urllib.request.urlopen(req, timeout=120) as r:
            v = json.loads(r.read())
        if "error" in v:
            raise RuntimeError(f"{method}: {v['error']}")
        return v["result"]

    def call(self, tool_, **args):
        res = self.rpc("tools/call", {"name": tool_, "arguments": args})
        if res.get("isError"):
            raise RuntimeError(f"{tool_}: {res['content'][0].get('text')}")
        if "structuredContent" in res:
            return res["structuredContent"]
        c = res["content"][0]
        if c.get("type") == "image":
            return c
        try:
            return json.loads(c["text"])
        except Exception:
            return c.get("text")

    def tree(self):
        return {n["id"]: n for n in self.call("ui_get_tree")["nodes"]}

    def shot(self, path):
        img = self.call("ui_screenshot")
        raw = base64.b64decode(img["data"])
        with open(path, "wb") as f:
            f.write(raw)
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", path, "--out", path], capture_output=True)
        print(f"  {path}  ({len(raw) // 1024} KiB raw -> {os.path.getsize(path) // 1024} KiB)")


def write_wav(path, frames, sr=48000):
    """Mono list of floats, or a list of (l, r) pairs for stereo."""
    stereo = len(frames) > 0 and isinstance(frames[0], tuple)
    with wave.open(path, "wb") as w:
        w.setnchannels(2 if stereo else 1)
        w.setsampwidth(2)
        w.setframerate(sr)
        if stereo:
            w.writeframes(b"".join(struct.pack("<hh", int(max(-1, min(1, l)) * 30000), int(max(-1, min(1, r)) * 30000)) for l, r in frames))
        else:
            w.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, x)) * 30000)) for x in frames))


def synth(kind, seconds=8.0, sr=48000, bpm=124):
    n = int(seconds * sr)
    beat = 60 / bpm
    rnd = random.Random(7)
    out = []
    for i in range(n):
        t = i / sr
        b = t % beat
        if kind == "kick":
            x = math.sin(2 * math.pi * (50 + 120 * math.exp(-b * 30)) * b) * math.exp(-b * 7)
        elif kind == "bass":
            f = [55, 55, 65.4, 49][int(t / (beat * 2)) % 4]
            x = 0.6 * math.tanh(3 * math.sin(2 * math.pi * f * t)) * (0.4 + 0.6 * math.exp(-(t % (beat / 2)) * 6))
        elif kind == "vox":
            f = [220, 247, 196, 262, 220, 330][int(t / (beat * 2)) % 6] * (1 + 0.012 * math.sin(2 * math.pi * 5.5 * t))
            env = 0.5 + 0.5 * math.sin(2 * math.pi * t / (beat * 2)) ** 2
            x = env * sum(math.sin(2 * math.pi * f * k * t) / k ** 1.3 for k in range(1, 7)) * 0.4
        elif kind == "pad":
            # stereo: detuned voices per side, so scopes and width meters have an image (D79)
            amp = 0.6 + 0.4 * math.sin(2 * math.pi * 0.25 * t)
            xl = 0.18 * amp * sum(math.sin(2 * math.pi * f * t + k) for k, f in enumerate([174.6, 220, 261.6, 329.6]))
            xr = 0.18 * amp * sum(math.sin(2 * math.pi * f * 1.004 * t + 2 * k) for k, f in enumerate([174.6, 220, 261.6, 329.6]))
            out.append((xl, xr))
            continue
        else:  # hats
            hb = t % (beat / 2)
            x = (rnd.random() * 2 - 1) * math.exp(-hb * 60) * 0.7
        out.append(x)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7491)
    ap.add_argument("--theme", default="console")
    ap.add_argument("--out", default=None)
    ap.add_argument("--only", default="", help="comma list: workspace,eq,compressor,…")
    ap.add_argument("--workspace", default="", help="workspace preset to show first, e.g. arrange_session")
    ap.add_argument("--audio", action="store_true", help="play (master muted) so analyzers, meters and GR show data")
    a = ap.parse_args()
    out = a.out or f"docs/theme/{a.theme}"
    os.makedirs(out, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "theme-shots", "version": "0"}})
    print("theme:", m.call("ui_theme_set", id=a.theme)["name"])
    if a.workspace:
        try:
            m.call("workspace_switch", name=a.workspace)
            print("workspace:", a.workspace)
        except RuntimeError as e:
            print("  workspace:", e)

    tmp = tempfile.mkdtemp(prefix="3daw-shots-")
    names = [("Kick", "kick", 0xFF8A00), ("Bass", "bass", 0x00E5FF), ("Vox", "vox", 0xFF2BD6), ("Pad", "pad", 0x8F6BFF), ("Hats", "hats", 0xB6FF00)]
    tracks = {}
    medias = {}
    for nm, kind, col in names:
        p = os.path.join(tmp, kind + ".wav")
        write_wav(p, synth(kind))
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        tracks[nm] = tid
        medias[nm] = media
        starts = {"Kick": [0, 4, 8, 12], "Bass": [0, 8], "Vox": [2, 10], "Pad": [0], "Hats": [1, 5, 9, 13]}[nm]
        for s in starts:
            ln = 16 if nm == "Pad" else (8 if nm in ("Bass", "Vox") else 3)
            m.call("clip_add", track=tid, media=media, start=s * 4 * Q, length=ln * 4 * Q if nm == "Pad" else ln * 4 * Q // 2, name=kind)
    vox = tracks["Vox"]
    vox_media = medias["Vox"]
    # the workspace rack: EQ, compressor, reverb on Vox (R14: compact rack summaries)
    for kind in ["eq", "compressor", "reverb"]:
        dev = m.call("device_add", track=vox, kind=kind)["created"]
        if kind == "eq":
            shape_eq(m, dev)
    # one track per tool, so each editor gets the whole device area (D67 full editor area)
    tools = ["eq", "compressor", "limiter", "multiband", "saturator", "delay", "reverb", "tune", "shaper"]
    # D79 analysis devices (on a stereo pad clip so scopes and width meters show an image)
    tools += ["scope", "correlation", "spectrum", "loudness", "width"]
    analysis = {"scope", "correlation", "spectrum", "loudness", "width"}
    tool_tracks = {}
    for kind in tools:
        tid = m.call("track_add", name=kind.upper(), color=0x5D7187)["created"]
        src_media = medias["Pad"] if kind in analysis else vox_media
        if src_media is not None:
            m.call("clip_add", track=tid, media=src_media, start=(0 if kind in analysis else 2) * 4 * Q, length=(16 * 4 * Q) if kind in analysis else 8 * 4 * Q // 2, name="pad" if kind in analysis else "vox")
        dev = m.call("device_add", track=tid, kind=kind)["created"]
        if kind == "eq":
            shape_eq(m, dev)
        tool_tracks[kind] = (tid, dev)
    m.call("transport_loop", on=True, start=0, end=16 * Q)
    if a.audio:
        # analyzers and meters need the engine running; keep the speakers quiet
        for tr in m.call("project_get").get("tracks", []):
            if tr.get("name") in ("Main", "Master"):
                m.call("track_set_mute", track=tr["id"], on=True)
                m.call("track_set_gain", track=tr["id"], db=-60)
        try:
            m.call("transport_play")
        except RuntimeError as e:
            print("  play:", e)
        time.sleep(2.0)
    only = set(x for x in a.only.split(",") if x)

    def want(k):
        return not only or k in only

    t = m.tree()
    hdr = f"arrangement.track.{vox}.header"
    if hdr in t:
        m.call("ui_click", id=hdr)
    time.sleep(0.5)
    if want("workspace"):
        m.shot(os.path.join(out, "workspace.png"))

    # full editor area: drag the device area's top edge up (layout stays the user's, D27)
    t = m.tree()
    if "area.divider.bottom" in t:
        x, y, w, h = t["area.divider.bottom"]["bounds"]
        m.call("ui_drag", **{"from": {"x": x + w / 2, "y": y + h / 2}, "to": {"x": x + w / 2, "y": 330}, "steps": 6})
    for kind in tools:
        if not want(kind):
            continue
        tid, dev = tool_tracks[kind]
        # the track list is longer than the short arrangement: open it up, select, close again
        t = m.tree()
        div = t.get("area.divider.bottom")
        if div:
            x, y, w, h = div["bounds"]
            m.call("ui_drag", **{"from": {"x": x + w / 2, "y": y + h / 2}, "to": {"x": x + w / 2, "y": 800}, "steps": 4})
        m.call("ui_click", id=f"arrangement.track.{tid}.header")
        t = m.tree()
        div = t.get("area.divider.bottom")
        if div:
            x, y, w, h = div["bounds"]
            m.call("ui_drag", **{"from": {"x": x + w / 2, "y": y + h / 2}, "to": {"x": x + w / 2, "y": 330}, "steps": 4})
        time.sleep(0.3)
        t = m.tree()
        rz = f"device_panel.device.{dev}.resize"
        win_w = m.call("ui_get_tree")["window"]["w"]
        if rz in t:
            x, y, w, h = t[rz]["bounds"]
            m.call("ui_drag", **{"from": {"x": x + w / 2, "y": y + h / 2}, "to": {"x": win_w - 8, "y": y + h / 2}, "steps": 6})
        time.sleep(1.0 if a.audio else 0.3)
        m.shot(os.path.join(out, f"{kind}.png"))
    if a.audio:
        try:
            m.call("transport_stop")
        except RuntimeError:
            pass


def shape_eq(m, eq):
    for band, v in [(0, {"on": True, "kind": "low_cut", "freq_hz": 80}), (1, {"on": True, "freq_hz": 380, "gain_db": -4.5, "q": 1.4}),
                    (2, {"on": True, "freq_hz": 2500, "gain_db": 3, "q": 0.9}), (3, {"on": True, "kind": "high_shelf", "freq_hz": 9000, "gain_db": 2.5})]:
        try:
            m.call("eq_set_band", device=eq, band=band, value=v)
        except RuntimeError as e:
            print("  eq band:", e)


if __name__ == "__main__":
    main()
