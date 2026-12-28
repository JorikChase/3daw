#!/usr/bin/env python3
"""D193 / D196 interface user test, offscreen over MCP: values first, then panels in any look.

    python3 -I scripts/usertest_interface.py [--binary zig-out/bin/3daw] [--out docs/tests/interface]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session  # noqa: E402
from aero_glass_shots import song  # noqa: E402


def toast(S):
    return (S.tree().get("value.toast") or {}).get("name", "")


def value_of(S, nid):
    v = (S.tree().get(nid) or {}).get("value")
    return v.get("current") if isinstance(v, dict) else v


def typed(S, text):
    S.call("ui_type", text=text)
    S.call("ui_key", key="enter")
    time.sleep(0.25)


def values(S):
    """D193: the same five gestures on a header field, a device bar, an EQ knob and the tempo."""
    t = S.tree()
    tid = next(k.split(".")[2] for k in t if k.startswith("arrangement.track.") and k.endswith(".header.gain"))
    gain = f"arrangement.track.{tid}.header.gain"
    dev = S.call("device_add", track=int(tid), kind="compressor")["created"]
    b = S.tree()[f"arrangement.track.{tid}.header"]["bounds"]  # [x, y, w, h] or a dict
    x, y = (b["x"], b["y"]) if isinstance(b, dict) else b[:2]
    S.call("ui_click", x=x + 40, y=y + 10)  # the name: the middle of the row is the I/O column
    time.sleep(0.5)
    t = S.tree()
    bars = [k for k, v in t.items() if v.get("name") == "Threshold" and v.get("role") == "slider"]
    for name, nid, text in [("volume", gain, "-6"), ("tempo", "transport.tempo", "98")] + ([("compressor", bars[0], "-20")] if bars else []):
        v0 = value_of(S, nid)
        S.call("ui_hover", id=nid)
        S.call("ui_key", key="enter")
        time.sleep(0.2)
        S.check("values", f"{name}.return_types", "value.edit" in S.tree(), "Return over the value opens the field")
        S.shot(f"value-{name}-typing")
        typed(S, text)
        v1 = value_of(S, nid)
        S.check("values", f"{name}.typed", v1 != v0, f"{v0} -> {v1}; {toast(S)}")
        S.call("ui_key", key="c", cmd=True)
        time.sleep(0.15)
        S.check("values", f"{name}.copied", toast(S).startswith("Copied"), toast(S))
        S.shot(f"value-{name}-copied")
        S.call("ui_double_click", id=nid)
        time.sleep(0.25)
        S.check("values", f"{name}.reset", " reset: " in toast(S), f"{value_of(S, nid)}; {toast(S)}")
        S.call("ui_hover", id=nid)
        S.call("ui_key", key="v", cmd=True)
        time.sleep(0.4)
        S.check("values", f"{name}.pasted", value_of(S, nid) == v1, f"{value_of(S, nid)}; {toast(S)}")
        S.call("ui_key", key="z", cmd=True)
        time.sleep(0.3)
        S.check("values", f"{name}.one_undo", value_of(S, nid) != v1, f"⌘Z: {value_of(S, nid)}")
    # away from a value ⌘C is still the clip's
    time.sleep(1.8)
    S.check("values", "toast.leaves", "value.toast" not in S.tree(), "the note goes by itself")
    clip = next(k for k in S.tree() if k.startswith("arrangement.track.") and ".clip." in k)
    S.call("ui_click", id=clip)
    S.call("ui_key", key="c", cmd=True)
    time.sleep(0.2)
    S.check("values", "clip.copy", toast(S) == "", "⌘C over a clip copies the clip, no value note")
    return dev


def look(S, area, look="", palette=""):
    r = S.call("ui_panel_look", area=area, look=look, palette=palette)
    time.sleep(0.25)
    return r


def looks(S):
    """D196: each panel its own look; the app's stays; from the panel's menu, the sheet and MCP."""
    areas = {}

    def walk(n):
        if n.get("editor"):
            areas.setdefault(n["editor"], n["id"])
        for c in n.get("children", []):
            walk(c)
    walk(S.call("area_list")["root"])
    arr, det, br, bar = (areas.get(k) for k in ("arrangement", "device_chain", "browser", "control_bar"))
    det = det or areas.get("clip")
    look(S, det, "console")
    look(S, br, "warm-paper")
    S.shot("panels-mixed")
    S.check("looks", "app.unchanged", S.call("ui_theme_list")["current"] == "classic", "the app look is still Classic")
    look(S, arr, "terminal")
    look(S, bar, "alien-studio")
    S.shot("panels-mixed-2")
    look(S, arr, "field", "nocturne")
    look(S, det, "3die-paper")
    look(S, br, "alien-studio-abyss")
    look(S, bar, "console")
    S.shot("panels-mixed-3")
    n = sum(k.startswith("transport.") for k in S.tree())
    for a in (arr, det, br, bar):
        look(S, a, "app", "look")
    S.check("looks", "bar.same_controls", n == sum(k.startswith("transport.") for k in S.tree()), f"{n} controls in the Console look too")
    S.call("ui_layout_look", part="panels")
    time.sleep(0.4)
    S.shot("sheet-panels")
    t = S.tree()
    cell = next(k for k, v in t.items() if k.startswith("ll.panel_look.") and v.get("name") == "Console")
    S.call("ui_click", id=cell)
    time.sleep(0.3)
    pal = next(k for k, v in t.items() if k.startswith("ll.panel_pal.") and v.get("name") == "Arcade")
    S.call("ui_click", id=pal)
    time.sleep(0.3)
    S.shot("sheet-panel-picked")
    S.call("ui_key", key="escape")
    time.sleep(0.3)
    S.shot("panel-look-and-palette")
    S.call("area_float", area=br)
    look(S, br, "minimal", "soft-console-light")
    S.shot("panel-floating")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/interface")
    ap.add_argument("--part", default="")
    a = ap.parse_args()
    with Session("interface", a.out, binary=a.binary, args=("--offscreen",)) as S:
        song(S.m)
        time.sleep(0.8)
        if a.part in ("", "values"):
            values(S)
        if a.part in ("", "looks"):
            looks(S)
    p, n = S.passed()
    print(f"{p}/{n}")
    os.makedirs(a.out, exist_ok=True)
    keep = os.path.join(a.out, "report.md")  # written by hand; the raw check list goes beside it
    old = open(keep).read() if os.path.exists(keep) else None
    S.write_report("Interface", "D193 values and D196 panel looks, by mouse and keys in the real app, offscreen.", [])
    os.replace(keep, os.path.join(a.out, "checks.md"))
    if old is not None:
        open(keep, "w").write(old)
    sys.exit(0 if p == n else 1)
