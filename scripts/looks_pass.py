#!/usr/bin/env python3
"""Every look × every layout over MCP (docs/ux/polish-all-looks.md). Opt-in, stdlib only.

    ./zig-out/bin/3daw --no-audio --no-plugin-scan --port 7610 --size 1440x900 &
    python3 -I scripts/looks_pass.py --port 7610 --out /tmp/looks/1440 [--project-als SET.als]

Builds a small demo (tracks, clips, every built-in tool on one track, a MIDI track) unless the
project already has tracks, then for each layout (workspace_switch) and each look (ui_theme_set):
  - a screenshot (<layout>/<look>.png, 1440 wide) and a contact sheet per layout
    (<layout>-sheet.png, looks tiled at 1/4 size, 4 per row in ui_theme_list order),
  - tree checks: visible nodes outside the window, interactive nodes overlapping other
    interactive nodes, interactive nodes under 12 pt, visible nodes of size 0,
  - the theme's own guard-rail warnings (ui_theme_get), and WCAG contrast of its text/surface pairs,
  - staleness: the tree of the first combination is captured again after visiting every other
    look and layout; ids, bounds and states must match (switching leaves nothing behind).
Writes <out>/report.json and <out>/report.md.
"""
import argparse, base64, json, os, struct, subprocess, sys, time, urllib.request, zlib

# ---------------------------------------------------------------- MCP


class Mcp:
    def __init__(self, port):
        self.url, self.n = f"http://127.0.0.1:{port}/mcp", 0
        self.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "looks-pass", "version": "1"}})

    def rpc(self, method, params=None):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        v = json.loads(urllib.request.urlopen(req, timeout=120).read())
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

    def png(self):
        r = self.rpc("tools/call", {"name": "ui_screenshot", "arguments": {}})
        return base64.b64decode(r["content"][0]["data"])


# ---------------------------------------------------------------- PNG (stdlib)


def png_decode(data):
    """8-bit RGBA / RGB non-interlaced PNG -> (w, h, rows of RGBA bytes)."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    i, idat, w, h, bpp = 8, b"", 0, 0, 4
    while i < len(data):
        n, typ = struct.unpack(">I4s", data[i:i + 8])
        body = data[i + 8:i + 8 + n]
        if typ == b"IHDR":
            w, h, _depth, ctype = struct.unpack(">IIBB", body[:10])
            bpp = 4 if ctype == 6 else 3
        elif typ == b"IDAT":
            idat += body
        i += 12 + n
    raw = zlib.decompress(idat)
    stride = w * bpp
    rows, prev = [], bytearray(stride)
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
        rows.append(line)
        prev = line
    if bpp == 3:
        rows = [bytearray(b"".join(bytes(r[x:x + 3]) + b"\xff" for x in range(0, len(r), 3))) for r in rows]
    return w, h, rows


def png_encode(w, h, rows):
    raw = b"".join(b"\x00" + bytes(r) for r in rows)
    chunk = lambda t, b: struct.pack(">I", len(b)) + t + b + struct.pack(">I", zlib.crc32(t + b) & 0xFFFFFFFF)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")


def downsample(img, k):
    w, h, rows = img
    out = []
    for y in range(0, h - k + 1, k):
        r = rows[y]
        out.append(bytearray(b"".join(bytes(r[x * 4:x * 4 + 4]) for x in range(0, w - k + 1, k))))
    return w // k, h // k, out


def sheet(tiles, cols):
    tw, th = tiles[0][1][0], tiles[0][1][1]
    n_rows = (len(tiles) + cols - 1) // cols
    W, H = cols * tw, n_rows * th
    rows = [bytearray(b"\x20\x20\x20\xff" * W) for _ in range(H)]
    for i, (_, (w, h, rs)) in enumerate(tiles):
        ox, oy = (i % cols) * tw, (i // cols) * th
        for y in range(min(h, th)):
            rows[oy + y][ox * 4:(ox + min(w, tw)) * 4] = rs[y][:min(w, tw) * 4]
    return W, H, rows


# ---------------------------------------------------------------- colour


def lum(h):
    h = h.lstrip("#")[:6]
    c = [int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    c = [x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4 for x in c]
    return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]


def contrast(a, b):
    x, y = sorted((lum(a), lum(b)), reverse=True)
    return (x + 0.05) / (y + 0.05)


PAIRS = [("text.primary", "surface.panel", 4.5), ("text.primary", "surface.raised", 4.5), ("text.secondary", "surface.panel", 4.5),
         ("text.secondary", "surface.hover", 3.0), ("text.dim", "surface.panel", 3.0), ("text.primary", "surface.inset", 4.5)]

# ---------------------------------------------------------------- tree checks

CONTAINERS = ("panel", "lane", "grid", "scroll_area", "track", "track_header", "ruler", "region", "window", "toolbar", "area", "group", "list", "editor")


def inter(a, b):
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    return max(0, min(ax + aw, bx + bw) - max(ax, bx)) * max(0, min(ay + ah, by + bh) - max(ay, by))


def checks(t):
    W, H = t["window"]["w"], t["window"]["h"]
    vis = [n for n in t["nodes"] if n["states"].get("visible")]
    act = [n for n in vis if n.get("actions") and n.get("role") not in CONTAINERS]
    out = {"outside": [], "overlap": [], "tiny": [], "zero": []}
    for n in vis:
        x, y, w, h = n["bounds"]
        if w <= 0 or h <= 0:
            out["zero"].append(n["id"])
        elif x < -1 or y < -1 or x + w > W + 1 or y + h > H + 1:
            out["outside"].append(f"{n['id']} {[round(v) for v in n['bounds']]}")
    for n in act:
        x, y, w, h = n["bounds"]
        if 0 < min(w, h) < 12 and n.get("role") not in ("handle", "separator", "meter"):
            out["tiny"].append(f"{n['id']} {w:.0f}x{h:.0f}")
    for i, a in enumerate(act):
        for b in act[i + 1:]:
            if a["id"].startswith(b["id"] + ".") or b["id"].startswith(a["id"] + "."):
                continue
            if inter(a["bounds"], b["bounds"]) > 4:
                out["overlap"].append(f"{a['id']} × {b['id']}")
    return out


def canon(t):
    hv = ("hovered", "pressed", "focused")
    return {n["id"]: (n.get("bounds"), {k: v for k, v in n["states"].items() if k not in hv}) for n in t["nodes"]}


# ---------------------------------------------------------------- demo


def demo(m):
    if len(m.call("project_get").get("tracks", [])) > 2:
        return
    import math, tempfile, wave
    path = os.path.join(tempfile.mkdtemp(), "tone.wav")
    sr = 48000
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(b"".join(struct.pack("<h", int(9000 * math.sin(2 * math.pi * (110 + 330 * ((i // 6000) % 4)) * i / sr) * (1 - (i % 12000) / 12000))) for i in range(sr * 4)))
    med = m.call("media_import", path=path)["media"]
    Q = 705600
    ids = []
    for name, col in (("Drums", 0xff6b6b), ("Bass", 0x4c9bff), ("Vox with a rather long track name", 0x6bd66b), ("Pad", 0xb072ff)):
        t = m.call("track_add", name=name, color=col)["created"]
        ids.append(t)
        for k in range(3):
            m.call("clip_add", track=t, media=med, start=k * 8 * Q, length=6 * Q)
    for k in ("eq", "compressor", "limiter", "multiband", "delay", "saturator", "reverb", "tune", "shaper"):
        m.call("device_add", track=ids[2], kind=k)
    # analysis devices (D79), an automation lane on Bass, loop-recorded takes on Pad (lanes shown)
    for k in ("scope", "correlation", "spectrum", "loudness", "width"):
        try:
            m.call("device_add", track=ids[0], kind=k)
        except RuntimeError as e:
            print(f"[looks] demo: {k}: {e}", file=sys.stderr)
    for fn, kw in (("auto_lane_add", dict(track=ids[1], addr={"owner": ids[1], "param": 0})),
                   ("takes_add_loop", dict(track=ids[3], media=med, start=0, length=8 * Q, loop_start=0, loop_end=4 * Q, name="Take")),
                   ("track_set_lanes_shown", dict(track=ids[3], on=True))):
        try:
            m.call(fn, **kw)
        except RuntimeError as e:
            print(f"[looks] demo: {fn}: {e}", file=sys.stderr)
    mt = m.call("track_add", name="Keys", color=0xffd23f)["created"]
    m.call("track_set_kind", track=mt, kind="midi")
    c = m.call("midi_clip_add", track=mt, start=0, length=8 * Q)["created"]
    for i in range(16):
        m.call("note_add", clip=c, key=60 + (i * 5) % 12, tick=i * Q // 2, length=Q // 2, velocity=0.7)
    # polish-3: instruments (D? docs/instruments.md) with notes and per-note expression, the Tune
    # graph's analysis on the Vox clip, two Session scenes with a clip per track
    inst = {}
    for kind, name in (("sampler", "Sampler"), ("drums", "Drum Rack"), ("specimen", "Specimen")):
        try:
            tr = m.call("track_add", name=name, color=0xff9f43)["created"]
            m.call("track_set_kind", track=tr, kind="midi")
            m.call("instrument_set", track=tr, kind=kind)
            c = m.call("midi_clip_add", track=tr, start=0, length=8 * Q)["created"]
            for i in range(12):
                n = m.call("note_add", clip=c, key=48 + (i * 5) % 24, tick=i * Q // 2, length=Q // 2, velocity=0.4 + (i % 4) * 0.15)
                if i == 3 and isinstance(n, dict) and n.get("created"):
                    try:
                        m.call("note_set_expression", note=n["created"], bend=2.0, pressure=0.7)
                    except RuntimeError:
                        pass
            inst[kind] = tr
        except RuntimeError as e:
            print(f"[looks] demo: {kind}: {e}", file=sys.stderr)
    try:
        p = m.call("project_get")
        vox = [t for t in p["tracks"] if t["id"] == ids[2]][0]
        tune = [d for d in vox.get("devices", []) if d.get("kind") == "tune"]
        if tune and vox.get("clips"):
            m.call("tune_analyse", device=tune[0]["id"], clip=vox["clips"][0]["id"])
        for k in range(2):
            sc = m.call("scene_add", name=f"Scene {k + 1}")["created"]
            for tr in [ids[0], ids[1]] + list(inst.values()):
                kw = dict(track=tr, scene=sc, length=4 * Q)
                if tr in (ids[0], ids[1]):
                    kw["media"] = med
                m.call("session_clip_add", **kw)
    except (RuntimeError, IndexError, KeyError) as e:
        print(f"[looks] demo: tune/session: {e}", file=sys.stderr)
    m.call("ui_click", id=f"arrangement.track.{ids[2]}.header")


def scene(m, sc, t):
    """Open one extra state: the palette (with the 3die orb launcher), a right-click menu as a
    list or radial on an empty part of the first lane."""
    if sc == "cmdk":
        m.call("ui_key", key="k", cmd=True)
        return
    if sc in ("ctx_list", "ctx_radial"):
        m.call("ui_menu_style", style="list" if sc == "ctx_list" else "radial")
        lanes = [n for n in t["nodes"] if n.get("role") == "track" and n["states"].get("visible")]
        if not lanes:
            raise RuntimeError("no visible track row")
        x, y, w, h = lanes[0]["bounds"]
        m.call("ui_right_click", x=x + w - 80, y=y + h / 2)
        return
    if sc == "analysis":  # the Drums track carries the analysis devices (D79)
        h = [n for n in t["nodes"] if n.get("role") == "track_header" and n.get("name") == "Drums"]
        if not h:
            raise RuntimeError("no Drums header")
        sel = [n for n in t["nodes"] if n.get("role") == "track" and n["states"].get("selected")]
        m.call("ui_click", id=h[0]["id"])
        return sel[0]["id"] + ".header" if sel else None  # put the selection back afterwards
    sel = [n for n in t["nodes"] if n.get("role") == "track" and n["states"].get("selected")]
    back = sel[0]["id"] + ".header" if sel else None
    by_name = lambda nm: [n for n in t["nodes"] if n.get("role") == "track_header" and n.get("name") == nm]
    if sc in ("sampler", "drumrack", "specimen", "tune"):
        h = by_name({"sampler": "Sampler", "drumrack": "Drum Rack", "specimen": "Specimen", "tune": "Vox with a rather long track name"}[sc])
        if not h:
            raise RuntimeError("no track for " + sc)
        m.call("ui_click", id=h[0]["id"])
        if sc == "tune":  # its tab: the rack shows Tune (and the tool area its graph)
            t2 = m.call("ui_get_tree")
            tab = [n for n in t2["nodes"] if n["id"].startswith("device_panel.tab.") and n.get("name") == "Tune"]
            if tab:
                m.call("ui_click", id=tab[0]["id"])
        return back
    if sc == "session":  # the main editor area shows the Session view (D75)
        arr = [n for n in t["nodes"] if n.get("role") == "area" and (n.get("value") or {}).get("editor") == "arrangement"]
        if not arr:
            raise RuntimeError("no arrangement area")
        aid = arr[0]["id"].removeprefix("area.")
        m.call("area_set", area=aid, editor="session")
        return ("area", aid, "arrangement")
    if sc == "chat":  # a local co-editing session (presence + chat panel)
        try:
            st = m.call("session_status")
            if st.get("role", "none") == "none":
                m.call("session_share")
                time.sleep(1.0)
            m.call("session_chat_send", text="polish pass: is the chat panel legible in this look?")
        except RuntimeError as e:
            raise RuntimeError("chat: " + str(e))
        m.call("ui_click", id="transport.chat")
        return ("click", "transport.chat")
    raise RuntimeError("unknown scene " + sc)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7610)
    ap.add_argument("--out", required=True)
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--looks", help="comma list (default: every theme in ui_theme_list)")
    ap.add_argument("--layouts", help="comma list (default: every preset)")
    ap.add_argument("--project-als")
    ap.add_argument("--no-sheets", action="store_true")
    ap.add_argument("--shot-looks", default="", help="comma list: only these looks keep scene screenshots (tree checks run for all)")
    ap.add_argument("--scenes", default="", help="comma list of extra scenes per combination: cmdk, ctx_list, ctx_radial, analysis, tune, sampler, drumrack, specimen, session, chat")
    a = ap.parse_args()
    m = Mcp(a.port)
    os.makedirs(a.out, exist_ok=True)
    if a.project_als:
        m.call("project_open_als", path=a.project_als)
        while m.call("status_get").get("job"):
            time.sleep(0.5)
    demo(m)
    looks = a.looks.split(",") if a.looks else [t["id"] for t in m.call("ui_theme_list")["themes"]]
    layouts = a.layouts.split(",") if a.layouts else [p["id"] for p in m.call("workspace_list")["presets"]]
    report = {"window": m.call("ui_get_tree")["window"], "looks": looks, "layouts": layouts, "combos": [], "themes": {}}
    first = None
    for lay in layouts:
        m.call("workspace_switch", name=lay)
        time.sleep(0.3)
        tiles = []
        os.makedirs(os.path.join(a.out, lay), exist_ok=True)
        for look in looks:
            t0 = time.time()
            m.call("ui_theme_set", id=look)
            time.sleep(0.25)
            g = m.call("ui_theme_get")
            t = m.call("ui_get_tree")
            if first is None:
                first = (lay, look, canon(t))
            png = m.png()
            path = os.path.join(a.out, lay, look + ".png")
            open(path, "wb").write(png)
            if not a.no_sheets:
                img = png_decode(png)
                tiles.append((look, downsample(img, 4 if img[0] >= 2000 else 2)))
            subprocess.run(["/usr/bin/sips", "-Z", "1440", path], capture_output=True)
            c = checks(t)
            report["combos"].append({"layout": lay, "look": look, "switch_s": round(time.time() - t0, 3), "warnings": g.get("warnings", []), "error": g.get("error", ""), **c})
            if look not in report["themes"]:
                cols = g.get("colors_all") or {}
                report["themes"][look] = {"chain": g.get("chain"), "variant": g.get("variant")}
            print(f"[looks] {lay} × {look}: outside {len(c['outside'])}, overlap {len(c['overlap'])}, tiny {len(c['tiny'])}", file=sys.stderr)
            for sc in [x for x in a.scenes.split(",") if x]:
                try:
                    restore = scene(m, sc, t)
                except RuntimeError as e:
                    report["combos"].append({"layout": lay, "look": look, "scene": sc, "error": str(e)[:200], "outside": [], "overlap": [], "tiny": [], "zero": [], "warnings": []})
                    continue
                time.sleep(0.2)
                ts = m.call("ui_get_tree")
                if not a.shot_looks or look in a.shot_looks.split(","):
                    sp = os.path.join(a.out, lay, f"{look}-{sc}.png")
                    open(sp, "wb").write(m.png())
                    subprocess.run(["/usr/bin/sips", "-Z", "1440", sp], capture_output=True)
                cs = checks(ts)
                report["combos"].append({"layout": lay, "look": look, "scene": sc, "warnings": [], "error": "", **cs})
                for _ in range(2):
                    m.call("ui_key", key="escape")
                if isinstance(restore, tuple) and restore[0] == "area":
                    m.call("area_set", area=restore[1], editor=restore[2])
                elif isinstance(restore, tuple) and restore[0] == "click":
                    if any(n["id"] == "dialog.chat" and n["states"].get("visible") for n in m.call("ui_get_tree")["nodes"]):
                        m.call("ui_click", id=restore[1])
                elif restore:
                    m.call("ui_click", id=restore)
                time.sleep(0.1)
        if tiles:
            W, H, rows = sheet(tiles, 4)
            open(os.path.join(a.out, f"{lay}-sheet.png"), "wb").write(png_encode(W, H, rows))
    lay, look, c0 = first
    m.call("workspace_switch", name=lay)
    m.call("ui_theme_set", id=look)
    time.sleep(0.3)
    c1 = canon(m.call("ui_get_tree"))
    stale = sorted(set(c0) ^ set(c1)) + [k for k in c0 if k in c1 and c0[k] != c1[k]]
    report["stale"] = stale[:200]
    json.dump(report, open(os.path.join(a.out, "report.json"), "w"), indent=1)
    md = [f"# looks × layouts at {report['window']['w']:.0f}×{report['window']['h']:.0f}", "",
          "| layout | look | switch s | outside | overlap | tiny | zero | theme warnings |", "|---|---|---|---|---|---|---|---|"]
    for c in report["combos"]:
        md.append(f"| {c['layout']} | {c['look']}{' · ' + c['scene'] if c.get('scene') else ''} | {c.get('switch_s', '')} | {len(c['outside'])} | {len(c['overlap'])} | {len(c['tiny'])} | {len(c['zero'])} | {'; '.join(c['warnings'])}{' ERROR ' + c['error'] if c['error'] else ''} |")
    md += ["", f"## Stale after switching back to {lay} × {look}: {len(stale)}", ""] + [f"- `{s}`" for s in stale[:40]]
    open(os.path.join(a.out, "report.md"), "w").write("\n".join(md) + "\n")
    print("\n".join(md))


if __name__ == "__main__":
    main()
