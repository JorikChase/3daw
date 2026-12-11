#!/usr/bin/env python3
"""Regression pass 2026-12-11: a short exploratory session in the default workspace over MCP
-> docs/tests/regression-2026-12-11/explore/.

One 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, dialogs on the MCP stub) from a fresh
start, used the way Jorik would after the D122 default: new project, two audio clips, warp,
Clip View, a group (⌘G), render to WAV + MP3, save, reopen. Inputs go through the OS queue
(ui_click / ui_key / ui_double_click) where a user would click; MCP builds the song.

    python3 -I scripts/usertest_regression_explore.py [--bin zig-out/bin/3daw]
"""
import argparse, os, struct, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q, select_track  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402
from usertest_render import read_wav, peak_db  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/regression-2026-12-11/explore")
    a = ap.parse_args()
    findings = []
    with Session("regression_explore", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report("Regression 2026-12-11, exploratory pass",
                          "Fresh start in the default workspace (D122), song built over MCP, the user steps (double-click, header clicks, ⌘G, save, open) through the OS input queue.",
                          findings)


def run(S, findings):
    m = S.m
    t = S.tree()
    ws = (t.get("workspace") or {}).get("value") or {}
    S.check("start", "default.workspace", ws.get("active") == "arrange_session", f"workspace {ws}")
    S.check("start", "default.no_tab_strip", not any(i.startswith("workspace.tab.") and n.get("states", {}).get("visible") for i, n in t.items()), "no visible workspace tabs (D122)")
    S.shot("fresh-start")

    proj = os.path.join(S.scratch, "Explore.3daw")
    m.call("project_new", path=proj)
    pj = m.call("project_get")
    S.check("new", "project_new.empty", not [x for x in pj["tracks"] if x.get("role") != "main"], f"tracks {[x['name'] for x in pj['tracks']]}")

    ids = {}
    for nm, kind in (("Drums", "drums"), ("Bass", "bass")):
        p = os.path.join(S.scratch, kind + ".wav")
        write_wav(p, synth(kind, seconds=4.0, bpm=120))
        med = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm)["created"]
        cid = m.call("clip_add", track=tid, media=med, start=0, length=8 * Q, name=kind)["created"]
        m.call("track_set_gain", track=tid, db=-6)
        ids[nm] = (tid, cid)
    time.sleep(0.4)
    S.shot("song")

    # warp
    tid, cid = ids["Drums"]
    m.call("clip_set_warp", clip=cid, on=True, mode="complex")
    c = next(c for x in m.call("project_get")["tracks"] if x["id"] == tid for c in x["clips"] if c["id"] == cid)
    S.check("warp", "warp.on_complex_loop", c["warp"]["on"] and c["warp"]["mode"] == "complex" and (c.get("loop") or {}).get("on"), f"warp {c['warp']}, loop {c.get('loop')}")

    # Clip View: double-click the clip's title strip
    t = S.tree()
    cn = next((n for i, n in t.items() if i.endswith(f".clip.{cid}")), None)
    if cn:
        x, y, w, h = cn["bounds"]
        m.call("ui_double_click", x=x + w / 3, y=y + 5)
        time.sleep(0.3)
    t = S.tree()
    cv = t.get("clip_view")
    S.check("clip view", "clip_view.opens", cv is not None and cv.get("states", {}).get("visible"), f"clip_view {cv and cv.get('name')}")
    S.check("clip view", "clip_view.editor", "clip_view.editor" in t, "the sample editor is shown")
    S.shot("clip-view")
    m.call("ui_key", key="escape")

    # group: click Drums header, ⇧-click Bass header, ⌘G
    t = S.tree()
    h1 = f"arrangement.track.{ids['Drums'][0]}.header"
    h2 = f"arrangement.track.{ids['Bass'][0]}.header"
    ok_h = h1 in t and h2 in t
    if ok_h:
        select_track(m, ids["Drums"][0])  # a click on the name (the header's centre is the I/O column)
        b = t[h2]["bounds"]
        m.call("ui_drag", **{"from": {"x": b[0] + 54, "y": b[1] + 10}, "to": {"x": b[0] + 54, "y": b[1] + 10}, "modifiers": {"shift": True}, "steps": 1})  # ⇧-click Bass's name
        m.call("ui_key", key="g", cmd=True)
    pj = m.call("project_get")
    groups = [x for x in pj["tracks"] if x.get("role") == "group" or x.get("kind") == "group"]
    members = [x["name"] for x in pj["tracks"] if groups and x.get("parent") == groups[0]["id"]]
    S.check("group", "cmd_g.groups_two_tracks", ok_h and len(groups) == 1 and sorted(members) == ["Bass", "Drums"], f"groups {[g['name'] for g in groups]}, members {members}")
    S.shot("group")

    # render: WAV + MP3 beside it
    out = os.path.join(S.scratch, "renders", "Explore.wav")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    r = m.call("render_export", path=out, start=0, end=8 * Q, mp3=True, mp3_kbps=192)
    for _ in range(400):
        if not m.call("status_get").get("job"):
            break
        time.sleep(0.05)
    mp3 = out[:-4] + ".mp3"
    okw = os.path.exists(out)
    info, ch = read_wav(out) if okw else ({}, [[]])
    S.check("render", "render.wav", okw and info.get("frames") == 8 * 24000 and peak_db(ch[0]) > -30, f"{info.get('frames')} frames, peak {peak_db(ch[0]) if okw else None}")
    head = open(mp3, "rb").read(12) if os.path.exists(mp3) else b""
    S.check("render", "render.mp3", head[:3] == b"ID3" or (len(head) > 1 and head[0] == 0xFF and head[1] & 0xE0 == 0xE0), f"{os.path.basename(mp3)} {os.path.getsize(mp3) if head else 0} bytes, head {head[:4]!r}")
    S.data["render"] = r

    # save, new, open again
    m.call("project_save", path=proj)
    before = m.call("project_get")
    m.call("project_new", path=os.path.join(S.scratch, "Other.3daw"))
    m.call("dialog_answer", paths=[proj])
    m.call("ui_key", key="o", cmd=True)
    for _ in range(200):
        pj = m.call("project_get")
        if any(x.get("name") == "Drums" for x in pj["tracks"]) and not m.call("status_get").get("job"):
            break
        time.sleep(0.05)
    def shape(p):
        return sorted((x["name"], x.get("role"), len(x["clips"]), tuple(sorted((c["start"], c["length"], c["warp"]["on"]) for c in x["clips"])), x.get("gain_db")) for x in p["tracks"])
    S.check("reopen", "reopen.same_song", shape(pj) == shape(before), f"{len(pj['tracks'])} tracks after ⌘O")
    gp = [x for x in pj["tracks"] if x.get("role") == "group" or x.get("kind") == "group"]
    S.check("reopen", "reopen.group_kept", len(gp) == 1 and sorted(x["name"] for x in pj["tracks"] if x.get("parent") == gp[0]["id"]) == ["Bass", "Drums"] if gp else False, f"groups {[g['name'] for g in gp]}")
    S.shot("reopened")


if __name__ == "__main__":
    sys.exit(main())
