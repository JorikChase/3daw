#!/usr/bin/env python3
"""D164/D165/D179 round 2: every Specimen view one click away, at a normal panel size, and the
journeys, floating onto MIDI, the racks and the route depth dial working -> docs/tests/specimen-round2/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front; nothing is played). Every gesture goes through the
OS input queue (ui_click / ui_right_click / ui_key / ui_type / ui_drag) and every edit is read back
from the project and the undo history:

  1. the Lab's header offers Classic and the three looks over the classic Lab (normal size);
  2. a right-click in the Lab opens its menu (looks, journeys, next look, Large); Greenhouse;
  3. ⌘⌥⇧Y cycles to the next look; the ⇧Space palette opens Observatory by name;
  4. normal-size shots of every look's genome; Large / Restore;
  5. the route depth dial: a drag sets the laid route's depth (one undo step);
  6. Athanor's one-scene journey: Bottle, then Float onto MIDI makes a MIDI track whose Specimen
     carries the bottle and plays the Specimen's notes;
  7. the shop counter: an order, herbs and Stir raise the match, Serve bottles and floats it;
  8. the three rack variants (list, ring, cabinet) with their new place types;
  9. the last look used is written to the user's prefs.

    python3 -I scripts/usertest_specimen_round2.py [--bin zig-out/bin/3daw]
"""
import argparse, glob, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402
from theme_shots import Q  # noqa: E402

S_DNA0, ROUTE0 = 27, 58
SRC0, ROUTE_ID0, HERB0, STIR, BOTTLE = 210, 32, 152, 166, 167
SLOT0, RACT0, PAGE0, JALT0, ORDER0 = 220, 180, 236, 240, 204
LOOK0, CLASSIC, LARGE, DEPTH, FLOAT, SERVE = 248, 251, 252, 253, 254, 255


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/specimen-round2")
    a = ap.parse_args()
    findings = [
        "Every view is one click away: the Lab's header (Classic, Observatory, Greenhouse, Athanor and the look's six screens, plus Large), its right-click menu (looks, both Athanor journeys, next look, Large), ⌘⌥⇧Y (next look) and the ⇧Space palette ('Specimen: …'). A new Specimen opens in the look last used, saved per user with the workspace prefs.",
        "A normal-size panel draws each screen at its design size (1040 x 600 pt) scaled to fit, text included; larger panels lay out wider; Large shows the Lab's area full size.",
        "Float onto MIDI is real: a new MIDI track whose Specimen carries the bottle (its snapshot slot) and plays the Specimen's first clip, in one undo step. The shop counter's Serve bottles the brew and floats it.",
        "The route depth dial drags the selected route's depth (one undo step per drag); Curve, Smooth and Range are marked 'later'.",
        "The racks are three variants (Observatory a list, Greenhouse a ring, Athanor a cabinet) with more place types (loops, layers, bounces, kits, samples, plug-in slots later); the rack's contents are still view state.",
    ]
    with Session("specimen-round2", a.out, a.bin, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "D164/D165/D179 round 2: every Specimen view one click away, and the journeys, floating, racks and depth dial working",
        "Song: an audio track with a sample clip and a MIDI track 'Keys' with a Specimen and a clip of 8 notes. Every input goes through the OS event queue; every edit is read back from the project and the undo history.",
        findings)


def run(S):
    m = S.m

    def tree():
        return S.tree()

    def lab():
        return (tree().get("lab") or {}).get("value") or {}

    def click(id_):
        t = tree()
        if id_ not in t:
            S.check("click", id_, False, "node not in the tree")
            return False
        b = t[id_]["bounds"]
        m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.25)
        return True

    def undo_steps():
        return m.call("history_get").get("undo_steps") or 0

    def tracks():
        return m.call("project_get").get("tracks", [])

    def specimen(name="Keys"):
        for t in tracks():
            if t.get("name") == name:
                for d in t.get("devices", []):
                    if d.get("kind") == "specimen":
                        return t, d
        return None, None

    def params(d):
        for k in ("params", "fx"):
            if isinstance((d or {}).get(k), list):
                return d[k]
        return []

    # ---- the song
    keys = m.call("track_add", name="Keys", kind="midi")["created"]
    m.call("instrument_set", track=keys, kind="specimen")
    clip = m.call("midi_clip_add", track=keys, start=0, length=4 * Q, name="riff")["created"]
    m.call("notes_add", clip=clip, notes=[{"tick": i * Q // 2, "length": Q // 2, "key": 60 + (i * 5) % 12, "velocity": 0.5 + 0.06 * i} for i in range(8)])
    m.call("workspace_switch", name="alien_studio")
    select_track(m, keys)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.5)

    # ---- 1. the header over the classic Lab
    t = tree()
    S.check("access", "header.classic", all(f"lab.proto.{i}" in t for i in (CLASSIC, LOOK0, LOOK0 + 1, LOOK0 + 2)), "Classic, Observatory, Greenhouse, Athanor in the Lab's header")
    S.shot("classic-with-switcher")
    # ---- 2. right-click menu
    lb = t["lab"]["bounds"]
    m.call("ui_right_click", x=lb[0] + lb[2] * 0.3, y=lb[1] + lb[3] * 0.6)
    time.sleep(0.4)
    t = tree()
    items = {n.get("name"): k for k, n in t.items() if k.startswith("ctx_menu.item.")}
    S.check("access", "rightclick.menu", "Greenhouse" in items and "Observatory" in items and any("Next look" in (x or "") for x in items), f"menu: {sorted(x for x in items if x)[:9]}")
    S.shot("rightclick-menu")
    if "Greenhouse" in items:
        m.call("ui_click", id=items["Greenhouse"])
        time.sleep(0.4)
    S.check("access", "rightclick.greenhouse", lab().get("proto") == 9, f"proto {lab().get('proto')}")
    # ---- 3. ⌘⌥⇧Y and the palette
    m.call("ui_key", key="y", cmd=True, alt=True, shift=True)
    time.sleep(0.4)
    S.check("access", "cycle.athanor", lab().get("proto") == 17, f"⌘⌥⇧Y -> proto {lab().get('proto')}")
    m.call("ui_key", key="space", shift=True)
    time.sleep(0.4)
    m.call("ui_type", text="Specimen: Observatory")
    time.sleep(0.5)
    S.shot("palette")
    m.call("ui_key", key="return")
    time.sleep(0.5)
    S.check("access", "palette.observatory", lab().get("proto") == 1, f"palette -> proto {lab().get('proto')}")
    # ---- 4. normal-size shots, Large / Restore
    for look, name in [(0, "observatory"), (1, "greenhouse"), (2, "athanor")]:
        click(f"lab.proto.{LOOK0 + look}")
        click("lab.proto.0")
        S.shot(f"{name}-genome-normal-size")
    click(f"lab.proto.{LARGE}")
    time.sleep(0.3)
    S.check("access", "large", lab().get("large") is True, f"large {lab().get('large')}")
    # ---- 5. the route depth dial (Observatory network)
    click(f"lab.proto.{LOOK0}")
    click("lab.proto.2")
    click(f"lab.proto.{SRC0 + 2}")
    click(f"lab.proto.{ROUTE_ID0 + 2 * 12 + 10}")
    _, dev = specimen()
    pr = params(dev)
    slot = next((k for k in range(16) if round(pr[ROUTE0 + k * 3]) == 3 and round(pr[ROUTE0 + k * 3 + 1]) == 10 and pr[ROUTE0 + k * 3 + 2] != 0), None)
    d0 = pr[ROUTE0 + slot * 3 + 2] if slot is not None else None
    u0 = undo_steps()
    t = tree()
    if f"lab.proto.{DEPTH}" in t:
        b = t[f"lab.proto.{DEPTH}"]["bounds"]
        cx, cy = b[0] + b[2] / 2, b[1] + b[3] / 2
        m.call("ui_drag", **{"from": {"x": cx, "y": cy}, "to": {"x": cx, "y": cy - 40}, "steps": 8})
        time.sleep(0.4)
    _, dev = specimen()
    pr = params(dev)
    d1 = pr[ROUTE0 + slot * 3 + 2] if slot is not None else None
    S.check("depth", "drag_sets_depth", d0 is not None and d1 is not None and d1 > d0 + 0.1, f"depth {d0} -> {d1}")
    S.check("depth", "one_step", undo_steps() == u0 + 1, f"undo steps {u0} -> {undo_steps()}")
    S.shot("observatory-depth-dial")
    # ---- 6. Athanor, one scene: Bottle, then Float onto MIDI
    click(f"lab.proto.{LOOK0 + 2}")
    click("lab.proto.4")
    click(f"lab.proto.{JALT0 + 1}")
    n_tracks = len(tracks())
    click(f"lab.proto.{BOTTLE}")
    u1 = undo_steps()
    click(f"lab.proto.{FLOAT}")
    time.sleep(1.0)
    tr_new = [t_ for t_ in tracks() if (t_.get("name") or "").startswith("Bottle")]
    ok_dev = bool(tr_new) and any(d.get("kind") == "specimen" for d in tr_new[-1].get("devices", []))
    notes = len(tr_new[-1].get("notes", [])) if tr_new else 0
    S.check("journey", "float.new_track", len(tracks()) == n_tracks + 1 and ok_dev, f"tracks {n_tracks} -> {len(tracks())}: {[t_.get('name') for t_ in tracks()]}")
    S.check("journey", "float.plays_the_notes", notes == 8, f"notes on the new track: {notes}")
    S.check("journey", "float.one_step", undo_steps() == u1 + 1, f"undo steps {u1} -> {undo_steps()}")
    S.shot("athanor-journey-one-scene")
    # ---- 7. the shop counter
    click(f"lab.proto.{JALT0 + 2}")
    click(f"lab.proto.{ORDER0 + 1}")
    m0 = lab().get("match", 0)
    for i in (HERB0 + 2, STIR, STIR, STIR):
        click(f"lab.proto.{i}")
    m1 = lab().get("match", 0)
    S.check("counter", "brewing_raises_match", m1 > m0, f"match {m0:.2f} -> {m1:.2f}")
    S.shot("athanor-shop-counter")
    n_tracks = len(tracks())
    click(f"lab.proto.{SERVE}")
    time.sleep(1.0)
    S.check("counter", "serve", lab().get("served") == 1 and len(tracks()) == n_tracks + 1, f"served {lab().get('served')}, tracks {n_tracks} -> {len(tracks())}")
    S.shot("athanor-shop-counter-served")
    # ---- 8. the racks
    for look, name in [(0, "observatory"), (1, "greenhouse"), (2, "athanor")]:
        click(f"lab.proto.{LOOK0 + look}")
        click("lab.proto.5")
        if look == 1:
            click(f"lab.proto.{PAGE0 + 1}")
        free = [i for i, x in enumerate(lab().get("rack", [])) if x == 0]
        if free:
            click(f"lab.proto.{SLOT0 + free[0]}")
        click(f"lab.proto.{SLOT0 + 4}")
        click(f"lab.proto.{RACT0 + 1}")
        S.check("rack", f"{name}.place_and_act", lab().get("rack_sel") == 4, f"rack {lab().get('rack')}, solo {lab().get('solo')}")
        S.shot(f"{name}-rack")
    # ---- 9. the look last used is saved per user
    click(f"lab.proto.{LOOK0 + 1}")
    time.sleep(2.5)
    found = None
    for f in glob.glob(os.path.join(S.home, "**", "*.zon"), recursive=True):
        try:
            txt = open(f, errors="replace").read()
        except OSError:
            continue
        if "specimen_look" in txt:
            found = txt.split("specimen_look", 1)[1][:40]
    S.check("prefs", "last_look_saved", found is not None and "greenhouse" in found, f"prefs: specimen_look{found}")


if __name__ == "__main__":
    sys.exit(main())
