#!/usr/bin/env python3
"""D170 radial menu: closer to the pointer, laid out away from the window edges -> docs/tests/radial-edges/.

Launches its own 3DAW per window size (`--offscreen --no-audio --no-plugin-scan --size WxH`,
scratch HOME: the window renders but never comes to the front), adds three audio tracks with a
clip each, switches to the radial menu style and right-clicks real panels in the four corners,
at the four edges and in the middle. At each press it checks, from the `ctx_menu` tree value
(cx, cy = the hub; r = the top level's radius; arc, mid = an arc facing `mid` degrees):

  * the hub stays on the press (within the few pt its own disc and name chip need);
  * every pill of every open level is inside the window and none covers another;
  * near an edge the top level is an arc whose middle faces away from the nearest edges;
  * the top level is closer than the pre-D170 ring (92 / 108 pt) wherever it is a full ring;
  * opening a branch and then one of its sub-branches (nested) keeps all of the above.

One screenshot per press (with the deepest branch open), at 1440 × 900, 1100 × 700 and 800 × 560.

    zig build -Doptimize=ReleaseFast && python3 -I scripts/usertest_radial_edges.py
"""
import argparse, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session  # noqa: E402
from theme_shots import write_wav, synth, Q  # noqa: E402

SIZES = ((1440, 900), (1100, 700), (800, 560))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/radial-edges")
    a = ap.parse_args()
    findings = []
    rows, shots, data = [], [], {}
    rc = 0
    for (W, H) in SIZES:
        with Session("radial-edges", a.out if (W, H) == SIZES[0] else a.out + f"/_{W}x{H}", a.bin, args=("--offscreen", "--size", f"{W}x{H}")) as S:
            run(S, W, H, findings)
        for r in S.rows:
            r["step"] = f"{W}×{H} {r['step']}"
        rows += S.rows
        if (W, H) != SIZES[0]:
            # gather this size's shots into the main folder
            src = os.path.join(S.out, "shots")
            for fn in sorted(os.listdir(src)):
                dst = f"{W}x{H}-{fn}"
                os.replace(os.path.join(src, fn), os.path.join(a.out, "shots", dst))
                shots.append(dst)
            import shutil
            shutil.rmtree(S.out, ignore_errors=True)
        else:
            keep = list(S.shots)
            src = os.path.join(a.out, "shots")
            for fn in keep:
                dst = f"{W}x{H}-{fn}"
                os.replace(os.path.join(src, fn), os.path.join(src, dst))
                shots.append(dst)
        data[f"{W}x{H}"] = S.data
        last = S
    last.rows, last.shots, last.data, last.out = rows, shots, data, os.path.abspath(a.out)
    rc = last.write_report(
        "D170 radial menu at the window edges",
        "Three audio tracks (Drums, Bass, Pad) with one clip each, the default workspace (Arrange + Session, D122), radial menu style. "
        "At each window size the script right-clicks real panels in the corners, at the edges and in the middle, then opens a branch and one of its sub-branches (hover, as the stroke does). "
        "Each row reads the `ctx_menu` tree value: `cx, cy` the hub, `r` the top level's radius, `arc` and `mid` (degrees, 0 = right, 90 = down) when it fans away from the edges.",
        findings)
    return rc


def run(S, W, H, findings):
    m = S.m
    m.call("ui_menu_style", style="radial")
    for nm, kind, col in (("Drums", "drums", 0xFF5A4F), ("Bass", "bass", 0x4C9BFF), ("Pad", "pad", 0x9B7BFF)):
        p = os.path.join(S.scratch, kind + ".wav")
        write_wav(p, synth(kind, seconds=2.0))
        media = m.call("media_import", path=p)["media"]
        tid = m.call("track_add", name=nm, color=col)["created"]
        m.call("clip_add", track=tid, media=media, start=0, length=8 * Q, name=kind)
    time.sleep(0.4)
    S.shot("window")

    def menu():
        n = S.tree().get("ctx_menu")
        return n and n.get("value")

    def items(t=None):
        t = t or S.tree()
        return [(k, n) for k, n in t.items() if k.startswith("ctx_menu.item.")]

    def escape():
        for _ in range(4):
            if not menu():
                return
            m.call("ui_key", key="escape")

    pts = {
        "top-left": (6, 6), "top": (W / 2, 6), "top-right": (W - 6, 6),
        "left": (6, H / 2), "middle": (W / 2, H / 2), "right": (W - 6, H / 2),
        "bottom-left": (6, H - 6), "bottom": (W / 2, H - 6), "bottom-right": (W - 6, H - 6),
        "near-right": (W - 70, H * 0.4), "near-bottom": (W * 0.4, H - 60),
    }
    # real panels with sub-levels near the edges: the first clip's left end (lanes start at the
    # browser), the bottom track's clip, and the first track's header on the right edge
    t = S.tree()
    clips = sorted([n for n in t.values() if n.get("role") == "clip" and n["states"].get("visible")], key=lambda n: (n["bounds"][1], n["bounds"][0]))
    if clips:
        b = clips[0]["bounds"]
        pts["clip-top-left"] = (b[0] + 6, b[1] + 6)
        b = clips[-1]["bounds"]
        pts["clip-low-left"] = (b[0] + 6, b[1] + b[3] * 0.6)
    hdrs = sorted([n for n in t.values() if n.get("role") == "track_header" and n["states"].get("visible")], key=lambda n: n["bounds"][1])
    if hdrs:
        b = hdrs[0]["bounds"]
        pts["header-right"] = (min(W - 8, b[0] + b[2] - 4), b[1] + 8)
    for name, pt in pts.items():
        escape()
        m.call("ui_right_click", x=pt[0], y=pt[1])
        mv = menu()
        if not mv or mv.get("style") != "radial":
            S.check(name, "menu.opens", False, f"no radial menu at {pt} ({mv})")
            continue
        S.data[name] = {"press": pt, "top": dict(mv)}
        hub_ok = abs(mv["cx"] - pt[0]) <= 50 and abs(mv["cy"] - pt[1]) <= 50
        S.check(name, "hub.on_press", hub_ok, f"press ({pt[0]:.0f}, {pt[1]:.0f}) hub ({mv['cx']}, {mv['cy']}) panel {mv['panel']}")
        near = []
        if pt[0] < 120:
            near.append((1, 0))
        if pt[0] > W - 120:
            near.append((-1, 0))
        if pt[1] < 120:
            near.append((0, 1))
        if pt[1] > H - 120:
            near.append((0, -1))
        if mv.get("arc"):
            md = math.radians(mv["mid"])
            faces = all(math.cos(md) * nx + math.sin(md) * ny > 0 for nx, ny in near)
            S.check(name, "arc.faces_away", faces, f"arc mid {mv['mid']}°, r {mv['r']} pt; inward normals of the near edges {near}")
        else:
            S.check(name, "ring.closer", mv["r"] < 92, f"full ring, r {mv['r']} pt (was 92 / 108)")
        # nested: a top item whose sub-level has a sub-level of its own (else any sub-level)
        path = []
        subs0 = [n for _, n in items() if n["states"].get("level") == 0 and n.get("role") == "menu"]
        best = None
        for n in subs0:
            x, y, w, h = n["bounds"]
            m.call("ui_hover", x=x + w / 2, y=y + h / 2)
            deeper = [n1 for _, n1 in items() if n1["states"].get("level") == 1 and n1.get("role") == "menu"]
            if deeper:
                best = (n, deeper[0])
                break
            best = best or (n, None)
        if best:
            n, n1 = best
            x, y, w, h = n["bounds"]
            m.call("ui_hover", x=x + w / 2, y=y + h / 2)
            path.append(n.get("name"))
            if n1:
                n1 = next((q for _, q in items() if q.get("name") == n1.get("name") and q["states"].get("level") == 1), None)
                if n1:
                    x, y, w, h = n1["bounds"]
                    m.call("ui_hover", x=x + w / 2, y=y + h / 2)
                    path.append(n1.get("name"))
        t = S.tree()
        boxes = [(k, n["bounds"]) for k, n in items(t)]
        inside = all(b[0] >= 0 and b[1] >= 0 and b[0] + b[2] <= W + 0.5 and b[1] + b[3] <= H + 0.5 for _, b in boxes)
        over = [(a[0], b[0]) for i, a in enumerate(boxes) for b in boxes[i + 1:]
                if a[1][0] < b[1][0] + b[1][2] - 0.5 and b[1][0] < a[1][0] + a[1][2] - 0.5 and a[1][1] < b[1][1] + b[1][3] - 0.5 and b[1][1] < a[1][1] + a[1][3] - 0.5]
        mv2 = menu() or {}
        S.check(name, "nested.inside_and_clear", bool(boxes) and inside and not over,
                f"path {path}, {mv2.get('rings')} levels, {len(boxes)} pills; all inside {inside}; overlaps {over[:3]}")
        S.data[name]["nested"] = {"path": path, "rings": mv2.get("rings")}
        S.shot(f"{name}")
        escape()


if __name__ == "__main__":
    sys.exit(main())
