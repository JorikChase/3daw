#!/usr/bin/env python3
"""D191 Layout & Look user test: the visual sheet for layouts, looks and each panel.

Over a busy 8-track arrangement, offscreen:
  1. the default Live view has no new chrome; ⌘⌥⇧W opens the sheet, Esc closes it;
  2. ⇧Space "Layout & Look" and the Layouts menu open it too;
  3. Layouts: a card per workspace with its thumbnail; a click switches; Save as mine adds yours;
  4. Looks: a card per look in its own colours; a click switches the look; Glass and the
     right-click style chips; the Specimen looks;
  5. Panels: the map; pick a panel, set its view, size, floating, glass; drag one onto another
     to swap them;
  6. the same by keys only (Tab, arrows, Return, V / F / G / S);
  7. the three Phase 1 sketches (tabs, sheet, map) screenshotted for docs/showcase/layout-look/.

    python3 -I scripts/usertest_layout_look.py [--binary zig-out/bin/3daw] [--out docs/tests/layout-look]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session  # noqa: E402
from aero_glass_shots import song  # noqa: E402

CAS = dict(cmd=True, alt=True, shift=True)


def ids(S, prefix):
    return sorted((k for k in S.tree() if k.startswith(prefix)), key=lambda k: int(k.rsplit(".", 1)[-1]) if k.rsplit(".", 1)[-1].isdigit() else -1)


def sheet(S):
    return S.tree().get("dialog.layout_look")


def state(S, key):
    n = sheet(S)
    return (n or {}).get("states", {}).get(key) if n else None


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/layout-look")
    a = ap.parse_args()
    with Session("layout-look", a.out, binary=a.binary, args=("--offscreen",)) as S:
        song(S.m)
        time.sleep(0.8)
        # 1. nothing new in the default view
        t = S.tree()
        S.check("default", "no.sheet", "dialog.layout_look" not in t and not any(k.startswith("ll.") for k in t), "no Layout & Look nodes while closed")
        S.shot("default-view")
        S.call("ui_key", key="w", **CAS)
        time.sleep(0.4)
        S.check("open", "chord.opens", sheet(S) is not None, "⌘⌥⇧W")
        S.shot("tabs-layouts")
        S.call("ui_key", key="escape")
        time.sleep(0.3)
        S.check("open", "esc.closes", sheet(S) is None, "Esc")
        # 2. ⇧Space and the Layouts menu
        S.call("ui_key", key="k", cmd=True)
        S.call("ui_type", text="layout look")
        time.sleep(0.4)
        S.call("ui_key", key="enter")
        time.sleep(0.4)
        S.check("open", "palette.opens", sheet(S) is not None, "⇧Space / ⌘K \"Layout & Look\"")
        S.call("ui_click", id="ll.done")
        time.sleep(0.3)
        S.check("open", "done.closes", sheet(S) is None, "Done")
        if "transport.layouts" in S.tree():
            S.call("ui_click", id="transport.layouts")
            time.sleep(0.4)
            items = [k for k, n in S.tree().items() if k.startswith("ctx_menu.item.") and "Layout & Look" in (n.get("name") or "")]
            S.check("open", "menu.item", bool(items), "Layouts menu item")
            if items:
                S.call("ui_click", id=items[0])
                time.sleep(0.4)
            S.check("open", "menu.opens", sheet(S) is not None, "Layouts ▸ Layout & Look…")
        else:
            S.check("open", "menu.button", False, "no Layouts button in the tree")
            S.call("ui_layout_look", part="layouts")
        # 3. layouts
        S.call("ui_layout_look", part="layouts")
        time.sleep(0.3)
        cards = ids(S, "ll.ws.")
        S.check("layouts", "cards", len(cards) >= 4, f"{len(cards)} layout cards")
        t = S.tree()
        other = next((c for c in cards if not t[c].get("states", {}).get("checked")), None)
        before = state(S, "workspace")
        if other:
            S.call("ui_click", id=other)
            time.sleep(0.5)
            S.check("layouts", "switch", state(S, "workspace") != before, f"{before} -> {state(S, 'workspace')}")
            S.shot("layouts-switched")
        n0 = len(ids(S, "ll.ws."))
        S.call("ui_click", id="ll.ws_save")
        time.sleep(0.5)
        S.check("layouts", "save.mine", len(ids(S, "ll.ws.")) == n0 + 1 and any(S.tree()[c].get("states", {}).get("yours") for c in ids(S, "ll.ws.")), "a card marked yours")
        S.call("ui_click", id=cards[0])  # back to the Live default
        time.sleep(0.4)
        # 4. looks
        S.call("ui_click", id="ll.tab.1")
        time.sleep(0.4)
        looks = ids(S, "ll.look.")
        S.check("looks", "cards", len(looks) >= 20, f"{len(looks)} look cards")
        S.shot("tabs-looks")
        for want in ("ll.look.2", "ll.look.14"):
            S.call("ui_click", id=want)
            time.sleep(0.8)
            lk = S.tree()[want].get("states", {}).get("look")
            S.check("looks", f"pick.{lk}", state(S, "look") == lk, f"look now {state(S, 'look')}")
        S.shot("looks-picked-alien")
        S.call("ui_click", id="ll.look.0")
        time.sleep(0.6)
        S.call("ui_click", id="ll.glass_app.0")
        time.sleep(0.2)
        S.check("looks", "glass.solid", S.tree()["ll.glass_app.0"].get("states", {}).get("checked"), "app glass Solid")
        S.call("ui_click", id="ll.glass_app.1")
        S.call("ui_click", id="ll.menus.1")
        time.sleep(0.2)
        S.check("looks", "menus.radial", S.tree()["ll.menus.1"].get("states", {}).get("checked"), "right-click Radial")
        S.call("ui_click", id="ll.menus.0")
        # 5. panels
        S.call("ui_click", id="ll.tab.2")
        time.sleep(0.4)
        t = S.tree()
        pans = ids(S, "ll.panel.")
        S.check("panels", "map", len(pans) >= 3, f"{len(pans)} panels in the map")
        S.shot("tabs-panels")
        free = [p for p in pans if (t[p].get("name") or "").lower() not in ("control bar", "status bar", "time ruler", "edit tools", "arrangement")]
        if len(free) >= 2:
            p0, p1 = free[0], free[1]
            S.call("ui_click", id=p0)
            time.sleep(0.2)
            S.check("panels", "select", S.tree()[p0].get("states", {}).get("selected"), t[p0].get("name"))
            mixer = [k for k, n in S.tree().items() if k.startswith("ll.view.") and n.get("name") == "Mixer"]
            if mixer:
                S.call("ui_click", id=mixer[0])
                time.sleep(0.3)
                S.check("panels", "view.mixer", S.tree()[p0].get("name") == "Mixer", S.tree()[p0].get("name"))
            S.call("ui_click", id="ll.place.1")
            time.sleep(0.4)
            S.check("panels", "float", S.tree()[p0].get("states", {}).get("place") == "floating", S.tree()[p0].get("states", {}).get("place"))
            S.call("ui_click", id="ll.glass.1")
            time.sleep(0.3)
            S.check("panels", "glass.clear", S.tree()[p0].get("states", {}).get("glass") == "clear", "per-panel glass")
            S.shot("panels-floating-clear")
            S.call("ui_click", id="ll.place.0")
            S.call("ui_click", id="ll.glass.0")
            time.sleep(0.3)
            n0, n1 = S.tree()[p0].get("name"), S.tree()[p1].get("name")
            S.call("ui_drag", **{"from": p0, "to": p1, "steps": 8})
            time.sleep(0.4)
            t = S.tree()
            S.check("panels", "drag.swap", t[p0].get("name") == n1 and t[p1].get("name") == n0, f"{n0} <-> {n1}")
            S.call("ui_drag", **{"from": p0, "to": p1, "steps": 8})  # and back
        else:
            S.check("panels", "free.panels", False, f"only {len(free)} free panels")
        # 6. keys only
        S.call("ui_key", key="escape")
        time.sleep(0.2)
        S.call("ui_key", key="w", **CAS)
        S.call("ui_key", key="1")
        S.call("ui_key", key="right")
        S.call("ui_key", key="enter")
        time.sleep(0.4)
        S.check("keys", "layout.by.keys", state(S, "workspace") is not None and state(S, "tab") == "layouts", f"now {state(S, 'workspace')}")
        S.call("ui_key", key="tab")
        S.call("ui_key", key="right")
        S.call("ui_key", key="enter")
        time.sleep(0.8)
        S.check("keys", "look.by.keys", state(S, "look") not in (None, "classic"), f"look {state(S, 'look')}")
        S.call("ui_key", key="tab")
        S.call("ui_key", key="right")
        before = state(S, "panel")
        S.call("ui_key", key="s")
        time.sleep(0.3)
        S.check("keys", "panels.by.keys", state(S, "tab") == "panels" and before is not None, f"panel {before}")
        S.shot("keys-panels")
        S.call("ui_key", key="escape")
        S.call("ui_theme_set", id="classic")
        S.call("workspace_switch", name="3daw_default")
        time.sleep(0.5)
        # 7. the three sketches
        for variant in ("tabs", "sheet", "map"):
            for part in (("layouts", "looks", "panels") if variant == "tabs" else ("panels",)):
                S.call("ui_layout_look", part=part, variant=variant)
                time.sleep(0.5)
                S.check("sketch", f"{variant}.{part}", state(S, "variant") == variant, f"{variant} / {part}")
                S.shot(f"sketch-{variant}-{part}")
        S.call("ui_layout_look", part="close", variant="tabs")
    ok, total = S.passed()
    S.write_report("D191 Layout & Look", "The visual sheet for layouts, looks and each panel, by mouse and by keys, offscreen over an 8-track arrangement.",
                   ["Phase 1 sketches: tabs (built default), sheet (all three parts stacked), map (the panel map first); see docs/showcase/layout-look/."])
    print(f"{ok}/{total} checks passed")
