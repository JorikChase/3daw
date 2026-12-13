#!/usr/bin/env python3
"""D158/D159/D161 phase 1: render the Specimen design study (src/ui/specimen_proto*.zig) into
docs/showcase/specimen/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front, nothing is played), builds one MIDI track with a
Specimen carrying real edits (seeds, Atonality, Grow All, Mutate, Morph, DNA edits, locks, a star),
opens the Specimen Lab in the Alien Studio (⌘⌥Y), maximises its area and screenshots every
direction x screen via the study's own switch strip (ui_click on lab.proto.N).

    python3 -I scripts/specimen_showcase.py [--bin zig-out/bin/3daw] [--only A1,B3] [--width 1800]
"""
import argparse, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402

DIRS = ["A", "B", "C"]
SCREENS = ["genome", "helix", "network", "learn", "orb-journey"]

# Specimen param indices (core.fx.specimen)
SEED_A, SEED_B, MORPH, MUTATE = 4, 5, 1, 2
ATON, MODE, GROW_ALL, DNA0, LOCKS = 24, 25, 26, 27, 39
STAR0, STAR_N = 40, 9


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/showcase/specimen")
    ap.add_argument("--only", default="")
    ap.add_argument("--width", type=int, default=1800, help="PNG width after downscaling (px)")
    a = ap.parse_args()
    only = {x.strip().upper() for x in a.only.split(",") if x.strip()}
    os.makedirs(a.out, exist_ok=True)
    scratch = os.path.join(os.path.dirname(os.path.abspath(a.out)), ".specimen-tmp")
    with Session("specimen-showcase", scratch, a.bin, env={"TDAW_SPECIMEN_PROTO": "A1"}, args=("--offscreen",)) as S:
        run(S, a, only)
    subprocess.run(["rm", "-rf", scratch])
    ok, n = S.passed()
    print(f"{ok}/{n} checks")
    return 0 if ok == n else 1


def run(S, a, only):
    m = S.m
    m.call("workspace_switch", name="alien_studio")
    t = m.call("track_add", name="Specimen", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="specimen")["created"]

    def setp(i, v):
        m.call("fx_set_param", device=dev, param=i, value=v)

    # a Specimen with history: bred, mutated a little, three DNA edits, two locks, one star on
    for i, v in [(SEED_A, 417), (SEED_B, 2203), (MORPH, 0.18), (MUTATE, 0.14), (ATON, 0.31), (MODE, 1), (GROW_ALL, 0.58)]:
        setp(i, v)
    for k, v in [(5, 0.22), (6, 0.12), (10, -0.15)]:
        setp(DNA0 + k, v)
    setp(LOCKS, (1 << 0) | (1 << 7))
    setp(STAR0 + 0, 1)  # star 1 on (cutoff)
    setp(STAR0 + STAR_N + 0, 1)  # star 2 on
    setp(STAR0 + STAR_N + 2, 1)  # star 2 -> FM
    select_track(m, t)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.4)
    tree = S.tree()
    S.check("open", "lab", "lab" in tree and (tree["lab"].get("value") or {}).get("proto") == 1, f"lab: {tree.get('lab', {}).get('value')}")

    def find_area(n):
        if n.get("editor") == "specimen_lab":
            return n.get("id")
        for k in n.get("children") or []:
            r = find_area(k)
            if r:
                return r
        return None

    area = find_area(m.call("area_list").get("root") or {})
    S.check("open", "area", area is not None, f"Lab area: {area}")
    if area:
        m.call("area_set", area=area, action="maximize")
        time.sleep(0.4)
    for d, dn in enumerate(DIRS):
        for s, sn in enumerate(SCREENS):
            tag = f"{dn}{s + 1}"
            if only and tag not in only:
                continue
            S.call("ui_click", id=f"lab.proto.{d}")
            S.call("ui_click", id=f"lab.proto.{3 + s}")
            time.sleep(0.5)
            v = (S.tree().get("lab") or {}).get("value") or {}
            S.check("shot", tag, v.get("proto") == 1 + d * 8 + s, f"proto {v.get('proto')}")
            path = os.path.abspath(os.path.join(a.out, f"{tag}-{sn}.png"))
            m.shot(path)
            subprocess.run(["/usr/bin/sips", "--resampleWidth", str(a.width), path, "--out", path], capture_output=True)
            print("  ", path, os.path.getsize(path) // 1024, "KiB")


if __name__ == "__main__":
    sys.exit(main())
