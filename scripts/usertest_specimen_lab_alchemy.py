#!/usr/bin/env python3
"""D149 Specimen Lab from the 3MAGIC / Alchemy panels: user test over MCP -> docs/tests/specimen-lab-alchemy/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front) and opens the one Specimen Lab from both entry
points, every gesture through the OS input queue (ui_click / ui_key):

  1. Alien Studio: ⌘⌥Y swaps the synth area to the Lab; Branches set to Velocity (one undo step);
  2. 3MAGIC: an EQ selected (device tab click), the toolbar's Lab chip only shows a hint
     ("Not a Specimen ..."), the grid stays the alchemy grid; the hint goes when the selection
     moves;
  3. the Specimen selected, the Lab chip opens the Lab in the grid area on that same device, the
     Alien Studio's edit already there (one editor, one state);
  4. an edit there (Branches: Key range) gets the same History name as the Alien Studio's;
  5. ⌘Z twice (project_undo) walks back through both edits, whichever entry point made them; the
     Alien Studio's Lab shows the undone state; ⌘⌥Y in 3MAGIC takes the grid back.

    python3 -I scripts/usertest_specimen_lab_alchemy.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/specimen-lab-alchemy")
    a = ap.parse_args()
    findings = [
        "The Lab chip on the 3MAGIC toolbar swaps the grid area to the Specimen Lab: the same editor as the Alien Studio's (one View.lab, edits through the same device commands), so the open band, undo steps and History names are shared. The 3MAGIC preset's grid area gets the Lab as its second view, so ⌘⌥Y goes back and forth there as in the Alien Studio; in another workspace (D27) the chip sets the area's editor to the Lab.",
        "Which Specimen: the selected device wins; with none selected, the Specimen on the selected track, else the project's first (the Lab's own rule). The chip selects that device so both entry points edit the same Specimen.",
        "A selected device that is not a Specimen, or a project without one, gives a one-line hint next to the chip (D142 style: dark glass pill, teal Lab accent) instead of opening the Lab; it goes as soon as the selection moves or the grid is clicked.",
        "D142's corner `alchemy_station` panels are not in the code yet (only the 3MAGIC grid editor is); the entry is `magic_ui.openLab(v, area)`, which a station panel can call when it lands.",
    ]
    with Session("specimen-lab-alchemy", a.out, a.bin, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "D149 Specimen Lab from the 3MAGIC / Alchemy panels",
        "Song: one MIDI track Alien with a Specimen and an EQ. The Lab is opened from the Alien Studio (⌘⌥Y) and from the 3MAGIC toolbar's Lab chip; every input goes through the OS event queue.",
        findings)


def run(S):
    m = S.m

    def val(id_, tree=None):
        return ((tree or S.tree()).get(id_) or {}).get("value") or {}

    def click(id_):
        tree = S.tree()
        if id_ not in tree:
            m.call("ui_click", id=id_)
        else:
            b = tree[id_]["bounds"]
            m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.3)

    def grid_editor():
        def walk(n):
            if n.get("id") == "area.grid":
                return n.get("editor")
            for k in n.get("children") or []:
                r = walk(k)
                if r:
                    return r
            return None
        return walk(m.call("area_list").get("root") or {}) or "?"

    def tab_selected(d):
        return ((S.tree().get(f"device_panel.tab.{d}") or {}).get("states") or {}).get("selected") is True

    def head_label():
        h = m.call("history_get", all=True)
        nodes = h.get("nodes") or []
        head = h.get("head")
        if head is None:
            for ms in h.get("milestones", []):
                if "head" in ms.get("kinds", []):
                    head = ms["id"]
        n = next((x for x in nodes if x["id"] == head), None)
        return (n or {}).get("label", "?")

    def undo_steps():
        return m.call("history_get").get("undo_steps")

    # ---------------------------------------------------------------- 1. Alien Studio
    m.call("workspace_switch", name="alien_studio")
    t = m.call("track_add", name="Alien", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="specimen")["created"]
    eq = m.call("device_add", track=t, kind="eq")["created"]
    select_track(m, t)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.4)
    tree = S.tree()
    S.check("alien", "lab.open", "lab" in tree and val("lab", tree).get("device") == dev, f"⌘⌥Y: Lab on device {val('lab', tree).get('device')} (Specimen {dev})")
    u0 = undo_steps()
    click("lab.mode.2")
    S.check("alien", "edit.velocity", val("lab").get("branches") == "Velocity", f"Branches: {val('lab').get('branches')}")
    label_alien = head_label()
    S.check("alien", "edit.one_step", undo_steps() == (u0 or 0) + 1, f"undo steps {u0} -> {undo_steps()}, History name '{label_alien}'")
    S.shot("alien-studio-lab")

    # ---------------------------------------------------------------- 2. 3MAGIC, not a Specimen
    m.call("workspace_switch", name="3magic")
    time.sleep(0.5)
    tree = S.tree()
    S.check("hint", "chip.shown", "magic.lab" in tree, "the 3MAGIC toolbar has the Lab chip")
    click(f"device_panel.tab.{eq}")
    S.check("hint", "eq.selected", tab_selected(eq), "the EQ's device tab is selected (a click on it)")
    click("magic.lab")
    tree = S.tree()
    hint = (tree.get("magic.lab_hint") or {}).get("name", "")
    S.check("hint", "hint.shown", "Not a Specimen" in hint, f"hint: '{hint}'")
    S.check("hint", "grid.stays", "lab" not in tree and grid_editor() == "magic", f"grid area editor: {grid_editor()}")
    S.shot("3magic-not-a-specimen-hint")

    # ---------------------------------------------------------------- 3. the Specimen: the same Lab
    click(f"device_panel.tab.{dev}")
    S.check("hint", "specimen.selected", tab_selected(dev), "the Specimen's device tab is selected")
    S.check("hint", "hint.goes_with_selection", "magic.lab_hint" not in S.tree(), "selecting the Specimen takes the hint away")
    click("magic.lab")
    tree = S.tree()
    lab = val("lab", tree)
    S.check("open", "lab.opened_in_grid", "lab" in tree and grid_editor() == "specimen_lab", f"grid area editor: {grid_editor()}")
    S.check("open", "lab.same_specimen", lab.get("device") == dev, f"Lab device {lab.get('device')} (Specimen {dev})")
    S.check("open", "lab.shared_state", lab.get("branches") == "Velocity", f"the Alien Studio's edit is here: Branches {lab.get('branches')}")
    S.shot("3magic-lab")

    # ---------------------------------------------------------------- 4. edit here, same History name
    u1 = undo_steps()
    click("lab.mode.3")
    lab = val("lab")
    S.check("edit", "edit.key_range", lab.get("branches") not in (None, "Velocity", "Off"), f"Branches: {lab.get('branches')}")
    S.check("edit", "edit.one_step", undo_steps() == (u1 or 0) + 1, f"undo steps {u1} -> {undo_steps()}")
    S.check("edit", "history.same_name", head_label() == label_alien, f"History name '{head_label()}' (Alien Studio: '{label_alien}')")

    # ---------------------------------------------------------------- 5. undo across both
    m.call("project_undo")
    time.sleep(0.3)
    S.check("undo", "undo.3magic_edit", val("lab").get("branches") == "Velocity", f"⌘Z 1: Branches {val('lab').get('branches')}")
    m.call("project_undo")
    time.sleep(0.3)
    S.check("undo", "undo.alien_edit", val("lab").get("branches") == "Off", f"⌘Z 2: Branches {val('lab').get('branches')} (the Alien Studio's edit, undone from 3MAGIC)")
    S.shot("3magic-lab-undone")
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.4)
    S.check("back", "shortcut.back_to_grid", grid_editor() == "magic" and "magic.lab" in S.tree(), f"⌘⌥Y: grid area editor {grid_editor()}")
    m.call("workspace_switch", name="alien_studio")
    time.sleep(0.5)
    S.check("back", "alien.sees_undo", val("lab").get("branches") == "Off" and val("lab").get("device") == dev, f"Alien Studio's Lab: Branches {val('lab').get('branches')}, device {val('lab').get('device')}")
    S.shot("alien-studio-after-undo")


if __name__ == "__main__":
    sys.exit(main())
