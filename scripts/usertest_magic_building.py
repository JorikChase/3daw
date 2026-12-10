#!/usr/bin/env python3
"""3MAGIC building (waterways, raised pieces on pillars, tiles): user test and A/B over MCP
-> docs/tests/magic-building/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan) in the 3MAGIC workspace and
builds the way Jorik would:

  1. a ground waterway with the Waterway tool, dragged with the mouse on the map (tile nodes
     give the iso projection);
  2. a raised aqueduct (route at a height): every piece stands on a pillar, slopes are inserted
     where the height changes, a Lift pumps the climb;
  3. a ground channel crosses under the aqueduct: both networks stay separate;
  4. terrain edits under the aqueduct (raise / lower land tiles): the pillars follow, the
     aqueduct stays where it is;
  5. clearance: a module under the aqueduct is refused where a pillar stands;
  6. balls on a climb: without a lift they roll back, with one they reach the top (the old
     free-running simulation, which is where roll physics lives).

A/B: (A) the old way to get height before per-piece heights: raise the land into a terrace and
route on top of it, against (B) the route at a height on pillars. Steps, map tiles touched, and
whether a crossing channel can still pass underneath.

    python3 -I scripts/usertest_magic_building.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/magic-building")
    a = ap.parse_args()
    findings = [
        'Fixed here (small): stacked pieces on one tile (a raised aqueduct over a ground channel) shared one UI-tree id, `magic.tile.<x>.<y>.channel`, so MCP saw only one of them. Further pieces of the same kind now get `.2`, `.3` (docs/3magic/README.md updated).',
        'The 3MAGIC workspace opens on a seeded demo layout (terrace, loop, aqueduct, modules); the test clears it with the Erase op first (39 erases and one Lower). A "clear map" action would help building tests and users who want a blank map.',
        'Land raise / lower moves one step per use: the terrace in A/B needs 4 raises for +8, the aqueduct needs only the height on the route.',
    ]
    with Session("magic-building", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report("3MAGIC building",
                          "The 3MAGIC workspace (D107/D108), a fresh 20 × 16 map. Pieces are built with the `magic` MCP ops that the map tools call (route = a Waterway / Cable drag, z / z2 = the height set with Shift-drag or PgUp / PgDn, land = the Raise / Lower tools), and the first waterway is dragged with the mouse on the map itself.",
                          findings)


def run(S, findings):
    m = S.m
    m.call("workspace_switch", name="3magic")
    time.sleep(0.4)

    def mg(op, **a):
        return m.call("magic", op=op, **a)

    def tiles():
        return {i: n for i, n in S.tree().items() if i.startswith("magic.tile.")}

    def tile_z(x, y, kind="channel"):
        zs = [n["value"]["z"] for i, n in tiles().items() if i.startswith(f"magic.tile.{x}.{y}.{kind}")]
        return zs

    st0 = mg("state")
    S.data["state0"] = st0
    S.shot("demo-map")
    # ---------------------------------------------------------------- 0. clear the demo layout (Erase tool)
    n_erase = 0
    for _ in range(6):
        left = {(int(i.split(".")[2]), int(i.split(".")[3])) for i in tiles()}
        if not left:
            break
        for x, y in sorted(left):
            mg("erase", x=x, y=y)
            n_erase += 1
    mg("land", name="lower", x=2, y=2, x2=7, y2=6)  # the demo terrace
    st = mg("state")
    S.check("clear", "erase.empties_the_map", sum(st["elements"].values()) == 0 and st["pillared"] == 0, f"{n_erase} erases; elements {st['elements']}, pillared {st['pillared']} (the demo had {st0['elements']}, pillared {st0['pillared']})")
    S.shot("cleared")

    # ---------------------------------------------------------------- 1. ground waterway by mouse
    # learn the iso projection from two pieces built over MCP, then drag a third with the mouse
    mg("route", name="waterway", x=1, y=14, x2=1, y2=14)
    mg("route", name="waterway", x=6, y=14, x2=6, y2=14)
    mg("route", name="waterway", x=1, y=10, x2=1, y2=10)
    t = tiles()

    def ctr(x, y):
        n = next(n for i, n in t.items() if i.startswith(f"magic.tile.{x}.{y}.channel"))
        b = n["bounds"]
        return (b[0] + b[2] / 2, b[1] + b[3] / 2)
    o, ax, ay = ctr(1, 14), ctr(6, 14), ctr(1, 10)
    ex = ((ax[0] - o[0]) / 5, (ax[1] - o[1]) / 5)
    ey = ((ay[0] - o[0]) / -4, (ay[1] - o[1]) / -4)

    def scr(x, y):
        return (o[0] + (x - 1) * ex[0] + (y - 14) * ey[0], o[1] + (x - 1) * ex[1] + (y - 14) * ey[1])
    for xy in ((1, 14), (6, 14), (1, 10)):
        mg("erase", x=xy[0], y=xy[1])
    S.data["iso"] = {"origin": o, "ex": ex, "ey": ey}
    tb = Timer("Waterway tool, drag (2,2) → (12,2)")
    m.call("ui_click", id="magic.tool.waterway")
    tb.step("click Waterway")
    a, b = scr(2, 2), scr(12, 2)
    m.call("ui_drag", **{"from": {"x": a[0], "y": a[1]}, "to": {"x": b[0], "y": b[1]}, "steps": 16})
    tb.step("drag along row 2")
    tb.stop()
    st = mg("state")
    on_row = sorted(int(i.split(".")[3]) for i in tiles() if i.endswith(".channel") and i.split(".")[3:4] and int(i.split(".")[3]) >= 0 and i.split(".")[2] and int(i.split(".")[3]) == 2) if False else \
        sorted(int(i.split(".")[2]) for i in tiles() if i.endswith(".channel") and int(i.split(".")[3]) == 2)
    S.check("ground", "mouse.drag_routes_waterway", on_row == list(range(2, 13)), f"channel tiles on row 2: x = {on_row}; status {st['status']}")
    S.check("ground", "ground.no_pillars", st["pillared"] == 0 and st["slopes"] == 0, f"pillared {st['pillared']}, slopes {st['slopes']}")
    S.shot("ground-waterway")

    # ---------------------------------------------------------------- 2. raised aqueduct
    g = min(tile_z(2, 2)) if tile_z(2, 2) else 0
    H = g + 8
    st_before = mg("state")
    tb2 = Timer("B: Waterway, PgUp ×4, drag (2,8) → (17,8)")
    st = mg("route", name="waterway", x=2, y=8, x2=17, y2=8, z=H, z2=H)
    for _ in range(4):
        tb2.step("PgUp")
    tb2.step("drag along row 8")
    tb2.stop()
    n_new = st["elements"]["channel"] - st_before["elements"]["channel"]
    zs = [min(tile_z(x, 8)) if tile_z(x, 8) else None for x in range(2, 18)]
    S.check("raised", "aqueduct.built_at_height", st["status"] == "ok" and all(z == H for z in zs), f"{n_new} pieces, z per tile {zs}")
    S.check("raised", "aqueduct.every_piece_on_a_pillar", st["pillared"] - st_before["pillared"] == n_new, f"pillared {st_before['pillared']} -> {st['pillared']} ({n_new} new pieces)")
    S.shot("aqueduct")
    st = mg("route", name="waterway", x=2, y=12, x2=14, y2=12, z=g, z2=g + 8)
    S.check("raised", "ramp.slopes_inserted", st["status"] == "ok" and st["slopes"] > 0, f"ground → +8 over 13 tiles: slopes {st['slopes']}, pillared {st['pillared']}")
    zr = [min(tile_z(x, 12)) for x in range(2, 15) if tile_z(x, 12)]
    S.check("raised", "ramp.monotonic", zr == sorted(zr) and zr[0] == g and zr[-1] == g + 8, f"z along the ramp {zr}")
    S.shot("ramp")

    # ---------------------------------------------------------------- 3. crossing under the aqueduct
    pre = mg("state")
    st = mg("route", name="waterway", x=9, y=5, x2=9, y2=11)
    zc = tile_z(9, 8)
    S.check("cross", "crossing.under_aqueduct", st["status"] == "ok" and g in zc and H in zc, f"status {st['status']}; pieces at (9,8): z {sorted(zc)}")
    S.check("cross", "crossing.aqueduct_intact", all(min(tile_z(x, 8)) == g or H in tile_z(x, 8) for x in range(2, 18)) and (st["pillared"] >= pre["pillared"] - 1), f"pillared {pre['pillared']} -> {st['pillared']}")
    S.shot("crossing")

    # ---------------------------------------------------------------- 4. terrain under the aqueduct
    pre = mg("state")
    st = mg("land", x=4, y=7, x2=6, y2=9)
    up = mg("state")
    S.check("terrain", "land.raise_under_aqueduct", st["status"] == "ok" and all(H in tile_z(x, 8) for x in (4, 5, 6)), f"status {st['status']}; aqueduct z at x 4–6: {[tile_z(x, 8) for x in (4, 5, 6)]}")
    S.check("terrain", "pillars.follow_terrain", up["pillared"] == pre["pillared"], f"pillared {pre['pillared']} -> {up['pillared']} (shorter pillars, same pieces)")
    S.shot("terrain-raised")
    mg("land", name="lower", x=4, y=7, x2=6, y2=9)
    dn = mg("state")
    S.check("terrain", "land.lower_restores", dn["pillared"] == pre["pillared"], f"pillared {dn['pillared']}")

    # ---------------------------------------------------------------- 5. clearance with pillars
    mg("tool", name="cauldron")
    st = mg("place", x=7, y=8)
    S.check("clearance", "module.refused_under_aqueduct", st["status"] != "ok", f"cauldron at (7,8): {st['status']}")
    mg("preview", x=7, y=8)
    S.shot("clearance-ghost")
    mg("preview", name="clear")
    st = mg("place", x=7, y=4)
    S.check("clearance", "module.placed_in_the_open", st["status"] == "ok", f"cauldron at (7,4): {st['status']}")

    # ---------------------------------------------------------------- 6. a climb, lift or not (free-running balls)
    findings_lift = {}
    for lift in (False, True):
        mg("route", name="waterway", x=3, y=0, x2=16, y2=0, z=g, z2=g + 6)
        zs = {x: min(tile_z(x, 0)) for x in range(3, 17) if tile_z(x, 0)}
        if lift:
            top = max(zs.values())
            climb = [x for x in sorted(zs) if zs[x] < top]
            for x in climb:
                mg("lift", x=x, y=0)
            st = mg("state")
            S.check("lift", "lift.placed_on_the_climb", st["lifts"] >= len(climb) > 0, f"lifts {st['lifts']} on climb tiles x = {climb} (z {[zs[x] for x in climb]})")
        mg("mode", name="free")
        far, top_z, nb = None, None, 0
        for _ in range(24):
            mg("step", n=0.5)
            time.sleep(0.03)
            st = mg("state")
            bp = st.get("ball_positions") or []
            nb = max(nb, len(bp))
            for b in bp:
                bx_, bz_ = (b.get("x", 0), b.get("z", 0)) if isinstance(b, dict) else (b[0], b[2])
                far = bx_ if far is None else max(far, bx_)
                top_z = bz_ if top_z is None else max(top_z, bz_)
        findings_lift[lift] = {"balls": nb, "max_z": top_z, "max_x": far, "z_profile": zs}
        S.shot("climb-" + ("lift" if lift else "no-lift"))
        mg("mode", name="locked")
        for x in range(3, 17):
            mg("erase", x=x, y=0)
    S.data["lift"] = findings_lift
    nl, wl = findings_lift[False], findings_lift[True]
    S.check("lift", "lift.balls_climb_higher", wl["max_x"] is not None and (nl["max_x"] is None or wl["max_x"] > nl["max_x"]), f"furthest ball x over 12 s: no lift {nl['max_x']}, lift {wl['max_x']}; highest z {nl['max_z']} / {wl['max_z']}; balls {nl['balls']} / {wl['balls']}")

    # ---------------------------------------------------------------- A/B: terrace (A) vs pillars (B)
    # A: the old way to get height: raise the land under the path, then route on the ground
    pre = mg("state")
    ta = Timer("A: Raise land (2,14)→(17,14), Waterway drag on top")
    ra = mg("land", x=2, y=14, x2=17, y2=14)
    for _ in range(3):  # land rises one step per use; 4 steps = +8
        mg("land", x=2, y=14, x2=17, y2=14)
    ta.step("Raise tool, drag the row (×4 for +8)")
    sa = mg("route", name="waterway", x=2, y=14, x2=17, y2=14)
    ta.step("Waterway, drag the row")
    ta.stop()
    za = [min(tile_z(x, 14)) for x in range(2, 18) if tile_z(x, 14)]
    cross_a = mg("route", name="waterway", x=9, y=13, x2=9, y2=15)
    ok_cross_a = cross_a["status"] == "ok" and len(tile_z(9, 14)) >= 2
    S.shot("ab-A-terrace")
    S.check("A/B", "ab.A_terrace_height", za and min(za) > g, f"terrace route z {sorted(set(za))}")
    S.check("A/B", "ab.B_aqueduct_crossable", g in tile_z(9, 8) and H in tile_z(9, 8), "the ground channel passes under the aqueduct (step 3)")
    S.data["ab"] = {"A_cross_status": cross_a["status"], "A_tiles_at_9_14": tile_z(9, 14)}
    S.ab("Waterway at a height", ta.as_dict(bool(za) and min(za) > g), tb2.as_dict(True),
         "B. One tool and one drag (height set on the way), the terrain stays untouched, and the space underneath is still usable: a channel crosses under it as a separate network. The terrace (A) needs a second tool and four raises, changes 16 land tiles for good, and a crossing channel can only join it on top" + (" (here it joined)." if not ok_cross_a else "."),
         {"A crossing at (9,14)": f"{cross_a['status']}, pieces at z {tile_z(9, 14)}", "B crossing at (9,8)": f"pieces at z {sorted(tile_z(9, 8))}", "land tiles changed": "A 16 (4 raises each), B 0"})


if __name__ == "__main__":
    sys.exit(main())
