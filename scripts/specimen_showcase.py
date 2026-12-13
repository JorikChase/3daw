#!/usr/bin/env python3
"""D164/D165 phase 1b: render and click through the Specimen study (all three looks:
Observatory, Greenhouse, Athanor;
(src/ui/specimen_proto*.zig) into docs/showcase/specimen-1b/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front, nothing is played), builds one MIDI track with a
Specimen carrying real edits, opens the Specimen Lab in the Alien Studio (⌘⌥Y), maximises its area
and walks the clickable prototype: every click is a ui_click on a `lab.proto.N` node of the UI tree
(the OS input path), every state change is read back from the `lab` node's value, and a screenshot
is taken after each screen's clicks.

    python3 -I scripts/specimen_showcase.py [--bin zig-out/bin/3daw] [--only A1,B,4] [--width 1800]
"""
import argparse, os, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402

SEED_A, SEED_B, MORPH, MUTATE = 4, 5, 1, 2
ATON, MODE, GROW_ALL, DNA0, LOCKS = 24, 25, 26, 27, 39
STAR0, STAR_N = 40, 9

# prototype node ids (specimen_proto.zig `Id`)
VIAL0, SEAL0, ROUTE0, HERB0 = 8, 20, 32, 152
SAMPLE, GRIND, STIR, BOTTLE = 164, 165, 166, 167
SLOT0, NEXT, NOTE0, SRC0 = 220, 190, 192, 210
RACT0, PAGE0, JALT0 = 180, 236, 240
EMPTY, BOTTLE0 = 168, 170


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/showcase/specimen-1b")
    ap.add_argument("--only", default="")
    ap.add_argument("--width", type=int, default=1800, help="PNG width after downscaling (px)")
    a = ap.parse_args()
    only = {x.strip() for x in a.only.split(",") if x.strip()}
    os.makedirs(a.out, exist_ok=True)
    scratch = os.path.join(os.path.dirname(os.path.abspath(a.out)), ".specimen-tmp")
    with Session("specimen-showcase", scratch, a.bin, env={"TDAW_SPECIMEN_PROTO": "A1"}, args=("--offscreen",)) as S:
        run(S, a, only)
    subprocess.run(["rm", "-rf", scratch])
    ok, n = S.passed()
    for row in S.rows:
        if not row["pass"]:
            print("FAIL", row)
    print(f"{ok}/{n} checks")
    return 0 if ok == n else 1


def run(S, a, only):
    m = S.m
    m.call("workspace_switch", name="alien_studio")
    t = m.call("track_add", name="Specimen", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="specimen")["created"]

    def setp(i, v):
        m.call("fx_set_param", device=dev, param=i, value=v)

    for i, v in [(SEED_A, 417), (SEED_B, 2203), (MORPH, 0.18), (MUTATE, 0.14), (ATON, 0.31), (MODE, 1), (GROW_ALL, 0.58)]:
        setp(i, v)
    for k, v in [(5, 0.22), (6, 0.12), (10, -0.15)]:
        setp(DNA0 + k, v)
    setp(LOCKS, (1 << 0) | (1 << 7))
    setp(STAR0 + 0, 1)
    setp(STAR0 + STAR_N + 0, 1)
    setp(STAR0 + STAR_N + 2, 1)
    select_track(m, t)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.4)
    S.check("open", "lab", val(S).get("proto") == 1, f"lab: {val(S).get('proto')}")

    def find_area(n):
        if n.get("editor") == "specimen_lab":
            return n.get("id")
        for k in n.get("children") or []:
            r = find_area(k)
            if r:
                return r
        return None

    area = find_area(m.call("area_list").get("root") or {})
    if area:
        m.call("area_set", area=area, action="maximize")
        time.sleep(0.4)

    def click(i):
        tree = S.tree()
        nid = f"lab.proto.{i}"
        if nid not in tree:
            S.check("click", nid, False, "node not in the tree")
            return
        b = tree[nid]["bounds"]
        m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.15)

    def shot(name):
        time.sleep(0.4)
        png = os.path.abspath(os.path.join(a.out, f"{name}.png"))
        jpg = png[:-4] + ".jpg"
        m.shot(png)
        # paper and watercolour textures make PNGs heavy: keep the showcase small (JPEG q82)
        subprocess.run(["/usr/bin/sips", "--resampleWidth", str(a.width), "-s", "format", "jpeg", "-s", "formatOptions", "82", png, "--out", jpg], capture_output=True)
        os.remove(png)
        print("  ", jpg, os.path.getsize(jpg) // 1024, "KiB")

    LOOK0 = 248
    PREV = 191

    def go(look, k):
        click(LOOK0 + look)
        click(k)
        v = val(S)
        S.check("screen", f"{'ABC'[look]}{k + 1}", v.get("proto") == 1 + look * 8 + k, f"proto {v.get('proto')}")

    names = ["genome", "helix", "network", "learn", "journey", "rack"]
    for look in range(3):
        L = "ABC"[look]

        def want(k):
            return not only or f"{L}{k + 1}" in only or str(k + 1) in only or L in only

        if want(0):
            go(look, 0)
            s0 = val(S).get("seals", 0)
            click(VIAL0 + 10)  # read Cutoff
            click(SEAL0 + 1)  # (un)seal Decay
            v = val(S)
            S.check("genome", f"{L}.vial.selects", v.get("gene") == 10, f"gene {v.get('gene')}")
            S.check("genome", f"{L}.seal.toggles", ((v.get("seals", 0) ^ s0) >> 1) & 1 == 1, f"seals {s0} -> {v.get('seals')}")
            if (v.get("seals", 0) >> 1) & 1 == 0:
                click(SEAL0 + 1)  # keep Decay sealed in the render
            shot(f"{L}1-genome")
        if want(1):
            go(look, 1)
            click(NOTE0 + 4)  # branch E
            S.check("helix", f"{L}.note.picks", val(S).get("note") == 4, f"note {val(S).get('note')}")
            shot(f"{L}2-helix")
        if want(2):
            go(look, 2)
            click(SRC0 + 2)  # Velocity
            r0 = val(S).get("routes_src", 0)
            click(ROUTE0 + 2 * 12 + 10)  # Velocity -> Cutoff
            v = val(S)
            S.check("network", f"{L}.route.toggles", v.get("src") == 2 and ((v.get("routes_src", 0) ^ r0) >> 10) & 1 == 1, f"src {v.get('src')} routes {r0} -> {v.get('routes_src')}")
            if (v.get("routes_src", 0) >> 10) & 1 == 0:
                click(ROUTE0 + 2 * 12 + 10)  # keep the route laid in the render
            shot(f"{L}3-network")
        if want(3):
            go(look, 3)
            if look == 2:
                click(EMPTY)
                click(SAMPLE)
                for i in [HERB0 + 3, HERB0 + 7, GRIND, HERB0 + 10, STIR, STIR, BOTTLE, HERB0 + 1, STIR, BOTTLE, HERB0 + 5, BOTTLE]:
                    click(i)
                v = val(S)
                S.check("brew", "C.path", v.get("brew_steps", 0) >= 9, f"brew path points {v.get('brew_steps')}")
                S.check("brew", "C.bottles", v.get("bottles", 0) >= 3, f"bottles {v.get('bottles')}")
            else:
                click(SAMPLE)
                click(BOTTLE0 + 2)
                v = val(S)
                S.check("learn", f"{L}.pick", v.get("poured") is True and v.get("pick") == 2, f"poured {v.get('poured')} pick {v.get('pick')}")
            shot(f"{L}4-learn")
        if want(4):
            go(look, 4)
            for _ in range(5):
                click(PREV)
            for _ in range(3 if look == 2 else 4):
                click(NEXT)
            S.check("journey", f"{L}.steps", val(S).get("step") in (3, 4), f"step {val(S).get('step')}")
            if look == 2:
                # phase 1c: two alternatives to the station strip
                click(JALT0 + 1)
                S.check("journey", "C.scene", val(S).get("jalt") == 1, f"jalt {val(S).get('jalt')}")
                shot("C5b-scene")
                click(JALT0 + 2)
                S.check("journey", "C.counter", val(S).get("jalt") == 2, f"jalt {val(S).get('jalt')}")
                shot("C5c-counter")
                click(JALT0 + 1)
            else:
                shot(f"{L}5-journey")
        if want(5):
            go(look, 5)
            page = [0, 1, 0][look]
            click(PAGE0 + page)
            S.check("rack", f"{L}.page", val(S).get("page") == page, f"page {val(S).get('page')}")
            free = [i for i, x in enumerate(val(S).get("rack", [])) if x == 0]
            if free:
                click(SLOT0 + free[0])
                after = val(S).get("rack", [])
                S.check("rack", f"{L}.placed", after[free[0]] != 0 and after.count(0) >= 2, f"rack {after}")
            sel = [4, 1, 3][look]
            click(SLOT0 + sel)
            m0 = val(S).get("mute", 0)
            click(RACT0 + [2, 1, 0][look])  # A: choke group, B: solo, C: mute
            click(RACT0 + 4)  # key range +1
            v = val(S)
            S.check("rack", f"{L}.actions", v.get("rack_sel") == sel and (v.get("choke_sel", 0) != 0 or v.get("solo", 0) != 0 or v.get("mute", 0) != m0), f"sel {v.get('rack_sel')} choke {v.get('choke_sel')} solo {v.get('solo')} mute {v.get('mute')} span {v.get('span_sel')}")
            shot(f"{L}6-rack")


def val(S):
    return (S.tree().get("lab") or {}).get("value") or {}


if __name__ == "__main__":
    sys.exit(main())
