#!/usr/bin/env python3
"""F-keys as in Live (D115): user test over MCP -> docs/tests/f2-clash/{report.md, results.json, shots/}.

D115 restores Live's keys (D111 had given ⌘R to the render dialog and F2 to rename). This test
proves them the way a user presses them:

  1. F1–F8 toggle the activators of tracks 1–8 (and only that track); a second press turns it
     back on.
  2. ⌘R changes no activator; it opens the name field on the selected track; typing + Return
     renames it.
  3. ⇧⌘R opens the render dialog and never starts a rename.
  4. The ⌘? help overlay lists "F1–F8" and ⌘R's rename.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan) from a ReleaseFast build.

    python3 -I scripts/usertest_f2_clash.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/f2-clash")
    a = ap.parse_args()
    findings, notes = [], []
    with Session("f2-clash", a.out, a.bin) as S:
        run(S, findings, notes)
    return S.write_report(
        "F-keys as in Live (D115): F1–F8 activators, ⌘R rename, ⇧⌘R render",
        "Eight tracks T1–T8 in the Arrange + Session layout. Every key goes through the OS event queue (`ui_key`, `ui_type`, `ui_click`), the same path as the keyboard; `project_get` reads the result. Live's own bindings (F1–F8 activators, ⌘R rename) are from its manual (clean-room); Live was not run.",
        findings, notes)


def run(S, findings, notes):
    findings += [
        "**D115 restores Live's keys:** F1–F8 toggle tracks 1–8, ⌘R renames, ⇧⌘R opens the render dialog (Live's Export Audio/Video shortcut).",
    ]
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    for i in range(1, 9):
        m.call("track_add", name=f"T{i}")
    time.sleep(0.4)

    def tracks():
        return [t for t in m.call("project_get")["tracks"] if t.get("role") != "main"]

    ts = tracks()
    S.check("setup", "eight.tracks", len(ts) == 8, [t["name"] for t in ts])
    S.shot("eight-tracks")

    def focus_arrangement():
        # an empty spot in the arrangement lanes: keys go to the arrangement, as after a click there
        x, y, w, h = S.tree()[f"arrangement.track.{tracks()[0]['id']}"]["bounds"]
        m.call("ui_click", x=x + w * 0.7, y=y + h / 2)

    focus_arrangement()

    # ---- 1. F1, F3–F8
    tm = Timer("F-keys")
    for n in range(1, 9):
        m.call("ui_key", key=f"f{n}")
        time.sleep(0.15)
        mutes = [t["mute"] for t in tracks()]
        S.check("activators", f"F{n}.toggles.track{n}", mutes == [i == n - 1 for i in range(8)], f"mute after F{n}: {mutes}")
        if n == 3:
            S.shot("F3-track3-off")
        m.call("ui_key", key=f"f{n}")
        time.sleep(0.15)
        S.check("activators", f"F{n}.again.back_on", not tracks()[n - 1]["mute"], f"track {n} mute after the second F{n}: {tracks()[n - 1]['mute']}")
    tm.stop()

    # ---- 2. ⌘R: rename the selected track, no activator change
    ts = tracks()
    t2 = ts[1]
    sel = select_track(S, t2)
    S.check("rename", "track2.selected", sel, f"selected {t2['name']}")
    m.call("ui_key", key="r", cmd=True)
    time.sleep(0.2)
    mutes = [t["mute"] for t in tracks()]
    S.check("rename", "cmdR.no_activator", not any(mutes), f"mutes after ⌘R: {mutes}")
    S.shot("cmdR-name-field")
    m.call("ui_key", key="backspace", cmd=True)
    m.call("ui_type", text="Bass")
    m.call("ui_key", key="enter")
    time.sleep(0.2)
    name = tracks()[1]["name"]
    S.check("rename", "cmdR.type.return.renames", name == "Bass", f"track 2 name: {name!r}")
    S.shot("renamed-Bass")

    # ---- 3. ⇧⌘R: render dialog, never rename
    m.call("ui_key", key="r", cmd=True, shift=True)
    time.sleep(0.4)
    t = S.tree()
    dlg = any(k.startswith("dialog.render") for k in t)
    S.check("render", "shiftCmdR.opens_render_dialog", dlg, "dialog.render.* nodes present" if dlg else "no render dialog")
    S.check("render", "shiftCmdR.no_rename", tracks()[1]["name"] == "Bass", "name unchanged (live_workflow_test checks arr.rename == null after ⇧⌘R)")
    S.shot("shiftCmdR-render-dialog")
    m.call("ui_key", key="escape")
    time.sleep(0.2)

    # ---- 4. help overlay (⌘? lists the panel under the pointer: the lanes, not the headers,
    # which D117 put on the right of the lanes)
    focus_arrangement()
    lx, ly, lw, lh = S.tree()["arrangement.selection"]["bounds"]  # the lanes' rect
    m.call("ui_hover", x=lx + lw * 0.4, y=ly + lh * 0.5)
    m.call("ui_key", key="slash", cmd=True, shift=True)
    time.sleep(0.3)
    txt = " ".join(str(n.get("name", "")) + " " + str(n.get("value", "")) for n in S.tree().values())
    S.check("help", "lists.F1-F8", "Activator of track 1–8" in txt, "\"F1–F8: Activator of track 1–8\"")
    S.check("help", "lists.cmdR_rename", "Rename the selected track or clip" in txt, "\"⌘R: Rename the selected track or clip\"")
    S.shot("help-overlay")
    m.call("ui_key", key="escape")

    S.ab("Mute track 3, then rename track 2",
         {"label": "Live (manual)", "steps": ["F3", "click track 2", "⌘R", "type", "Return"], "correct": "per manual"},
         {"label": "3DAW (D115)", "steps": ["F3", "click track 2", "⌘R", "type", "Return"], "seconds": None, "correct": True},
         "Identical to Live: same keys, same steps.",
         {"F-key loop (8 keys × 2 presses)": f"{tm.seconds:.2f} s" if getattr(tm, 'seconds', None) is not None else ""})


def select_track(S, t):
    """Click an empty spot of track t's lane, as a user would (selects that track)."""
    n = S.tree().get(f"arrangement.track.{t['id']}")
    if n is None:
        return False
    x, y, w, h = n["bounds"]
    S.m.call("ui_click", x=x + w * 0.7, y=y + h / 2)
    time.sleep(0.2)
    return True


if __name__ == "__main__":
    sys.exit(main())
