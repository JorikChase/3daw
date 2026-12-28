#!/usr/bin/env python3
"""Interface user test, offscreen over MCP: values (D193), panels in any look (D196), choosing with
live preview, own colours and undo (D191), and the workflow presets (D160).

    python3 -I scripts/usertest_interface.py [--binary zig-out/bin/3daw] [--out docs/tests/interface]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402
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
    S.call("ui_click", id="ll.seg.1")
    time.sleep(0.3)
    S.call("ui_click", id=named(S, "ll.panel_pal.", "Arcade"))
    time.sleep(0.3)
    S.shot("sheet-panel-picked")
    S.call("ui_key", key="escape")
    time.sleep(0.3)
    S.shot("panel-look-and-palette")
    S.call("area_float", area=br)
    look(S, br, "minimal", "soft-console-light")
    S.shot("panel-floating")


def named(S, prefix, name):
    return next(k for k, v in S.tree().items() if k.startswith(prefix) and v.get("name") == name)


def hover(S, nid, wait=0.35):
    S.call("ui_hover", id=nid)
    time.sleep(wait)


def current(S):
    r = S.call("ui_palette")
    return r["look"], r["palette"]


def choose(S):
    """D191/D196: hover shows, leaving reverts, a click keeps, Cmd+Z takes back; own colours."""
    def checked(prefix, name):
        return (S.tree()[named(S, prefix, name)].get("states") or {}).get("checked")

    S.call("ui_layout_look", part="looks")
    time.sleep(0.4)
    S.shot("sheet-looks")
    hover(S, named(S, "ll.look.", "Terminal"))
    S.shot("preview-look-hover")
    S.check("choose", "look.hover_is_not_a_choice", checked("ll.look.", "Classic") is True, "Classic stays marked while Terminal shows")
    hover(S, "ll.done")
    S.shot("preview-look-left")
    S.call("ui_click", id=named(S, "ll.look.", "Terminal"))
    time.sleep(0.4)
    S.check("choose", "look.click_keeps", current(S)[0] == "terminal", str(current(S)))
    S.call("ui_click", id=named(S, "ll.pal.", "Warm Paper"))
    time.sleep(0.4)
    hover(S, "ll.done")
    S.check("choose", "colours.apart_from_look", current(S) == ("terminal", "warm-paper"), str(current(S)))
    S.shot("look-with-other-colours")
    S.call("ui_key", key="z", cmd=True)
    S.call("ui_key", key="z", cmd=True)
    time.sleep(0.4)
    S.check("choose", "undo.both", current(S) == ("classic", ""), str(current(S)))
    S.call("ui_click", id="ll.own_new")
    time.sleep(0.3)
    S.shot("own-colours-start")
    for nid in ("ll.own.0.15", "ll.own.0.26", "ll.own.1.3", "ll.own.2.12"):
        S.call("ui_click", id=nid)
        time.sleep(0.2)
    hover(S, "ll.done")
    S.shot("own-colours-picked")
    S.call("ui_click", id="ll.own_save")
    time.sleep(0.4)
    S.check("choose", "own.saved_and_on", current(S)[1] == "own-1", str(S.call("ui_palette")["own"]))
    S.call("ui_key", key="escape")
    time.sleep(0.3)
    S.shot("own-colours-app")
    S.call("ui_palette", colors="#8a8a8a,#8a8a80,#7f7f8a", label="Hard case")
    time.sleep(0.3)
    S.shot("own-colours-hard-case")
    S.call("ui_palette", palette="look")
    S.call("ui_layout_look", part="panels")
    time.sleep(0.4)
    S.call("ui_click", id="ll.seg.0")
    time.sleep(0.3)
    hover(S, named(S, "ll.panel_look.", "Console"))
    S.shot("sheet-panels-hover")
    S.call("ui_click", id="ll.seg.1")
    time.sleep(0.3)
    S.shot("sheet-panels-colours")
    S.call("ui_layout_look", part="layouts")
    time.sleep(0.4)
    S.shot("sheet-layouts")
    hover(S, named(S, "ll.ws.", "Mixing"))
    S.shot("preview-layout-hover")
    hover(S, "ll.done")
    S.check("choose", "layout.reverts", S.call("workspace_list")["active"] == "arrange_session", "leaving the card brings the layout back")
    S.call("ui_key", key="escape")


PRESETS = ["production", "mixing", "mastering", "sound_design", "recording", "editing"]


def presets(S):
    """D160: each workflow preset by its shortcut, then by one click in the menu; reset."""
    for i, p in enumerate(PRESETS):
        S.call("ui_key", key=str(i + 2), ctrl=True, alt=True)
        time.sleep(0.5)
        S.check("presets", f"{p}.shortcut", S.call("workspace_list")["active"] == p, f"Ctrl+Opt+{i + 2}")
        S.shot(f"preset-{p}")
    S.call("ui_click", id="transport.layouts")
    time.sleep(0.3)
    S.shot("layouts-menu")
    S.call("ui_click", id=next(k for k, v in S.tree().items() if k.startswith("ctx_menu.item") and v.get("name", "").startswith("Mixing")))
    time.sleep(0.3)
    S.check("presets", "menu.one_click", S.call("workspace_list")["active"] == "mixing", "")
    S.call("ui_key", key="1", ctrl=True, alt=True)
    time.sleep(0.3)


def find_editor(n, ed):
    if n.get("editor") == ed:
        return n
    return next((r for r in (find_editor(k, ed) for k in n.get("children", [])) if r), None)


def contrast(S):
    """The known list of the whole-interface pass: keys, names on coloured fills, menus, maximise."""
    S.call("workspace_switch", name="arrange_session")
    time.sleep(0.4)
    head = next(k for k in S.tree() if k.startswith("arrangement.track.") and k.endswith(".header"))
    tid = int(head.split(".")[2])
    S.call("device_add", track=tid, kind="compressor")
    dark = S.call("track_add", name="Dark", kind="midi", color=0x1B2A6B, index=1)["created"]
    S.call("midi_clip_add", track=dark, start=0, length=16 * 705600, name="Dark clip")
    select_track(S.m, tid)
    for name in LOOKS:
        S.call("ui_theme_set", id=name)
        time.sleep(0.5)
        S.shot(f"look-{name}")
        if name in ("classic", "studio-light", "alien-studio"):
            S.call("ui_click", id="transport.layouts")
            time.sleep(0.3)
            S.shot(f"menu-{name}")
            S.call("ui_key", key="escape")
    S.call("ui_theme_set", id="classic")
    # a maximised area covers the dividers of the areas under it
    S.call("workspace_switch", name="mixing")
    time.sleep(0.4)
    mix = find_editor(S.call("area_list")["root"], "mixer")
    S.call("area_set", area=str(mix["id"]), action="maximize")
    time.sleep(0.4)
    left = [k for k, n in S.tree().items() if "divider" in k and n["bounds"][2] * n["bounds"][3] > 0]
    S.check("known", "maximise.no_dividers", not left, ", ".join(left))
    S.shot("maximised")
    S.call("area_set", area=str(mix["id"]), action="maximize")


LOOKS = ["classic", "console", "studio-light", "alien-studio", "terminal", "soft-console-light", "arcade", "3die-paper"]


def band(S):
    """A MIDI track with notes, a synth and effects, so every panel has something to show."""
    q = 705600
    t = S.call("track_add", name="Keys", kind="midi", color=0x4CC2D6, index=0)["created"]
    S.call("device_add", track=t, kind="station")
    S.call("device_add", track=t, kind="eq")
    c = S.call("midi_clip_add", track=t, start=0, length=16 * q, name="Chords")["created"]
    for b in range(4):
        for k in (0, 4, 7, 11):
            S.call("note_add", clip=c, key=60 + k + 2 * (b % 2), tick=b * 4 * q, length=3 * q, velocity=0.7)
    main = next((x["id"] for x in S.call("project_get")["tracks"] if x.get("role") == "main"), None)
    if main:
        for kind in ("eq", "compressor", "limiter"):
            S.call("device_add", track=main, kind=kind)
    S.call("workspace_switch", name="arrange_session")
    time.sleep(0.3)
    select_track(S.m, t)
    S.call("ui_double_click", id=f"arrangement.track.{t}.midi_clip.{c}")
    time.sleep(0.3)
    return t


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/interface")
    ap.add_argument("--part", default="", help="values, looks, choose, contrast or presets")
    ap.add_argument("--size", default="", help="window size, e.g. 1024x640")
    a = ap.parse_args()
    with Session("interface", a.out, binary=a.binary, args=("--offscreen",) + (("--size", a.size) if a.size else ())) as S:
        song(S.m)
        time.sleep(0.8)
        if a.part in ("", "values"):
            values(S)
        if a.part in ("", "looks"):
            looks(S)
        if a.part in ("", "choose"):
            choose(S)
        if a.part in ("", "contrast"):
            contrast(S)
        if a.part in ("", "presets"):
            band(S)
            presets(S)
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
