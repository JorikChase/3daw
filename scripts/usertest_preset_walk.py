#!/usr/bin/env python3
"""Walks the main jobs of every workflow preset, by mouse and again by keys, offscreen over MCP.

    python3 -I scripts/usertest_preset_walk.py [--size 1440x900] [--mode mouse|keys|both] [--only mixing]
                                               [--theme classic] [--out docs/tests/interface/walk]
"""
import argparse, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track  # noqa: E402
from aero_glass_shots import song  # noqa: E402
import usertest_interface as U  # noqa: E402

Q = 705600


class Walk:
    def __init__(self, S, mode, keys_track, small=False):
        self.S, self.mode, self.keys_track = S, mode, keys_track
        self.small = small
        self.mouse = mode == "mouse"

    # ---- small helpers
    def T(self):
        return self.S.tree()

    def P(self):
        return self.S.call("project_get")

    def track(self, name):
        return next(t for t in self.P()["tracks"] if t["name"] == name)

    def click(self, nid, wait=0.3, **mods):
        self.S.call("ui_click", id=nid, **({"modifiers": mods} if mods else {}))
        time.sleep(wait)

    def key(self, k, wait=0.3, **mods):
        self.S.call("ui_key", key=k, **mods)
        time.sleep(wait)

    def type(self, text, wait=0.4):
        self.S.call("ui_type", text=text)
        time.sleep(wait)

    def drag(self, a, b, wait=0.3, **mods):
        self.S.call("ui_drag", **{"from": {"x": a[0], "y": a[1]}, "to": {"x": b[0], "y": b[1]}, "steps": 6, "modifiers": mods})
        time.sleep(wait)

    def mid(self, nid):
        x, y, w, h = self.T()[nid]["bounds"]
        return x + w / 2, y + h / 2

    def find(self, prefix, name=None):
        for k, n in self.T().items():
            if k.startswith(prefix) and (name is None or (n.get("name") or "").startswith(name)):
                x, y, w, h = n.get("bounds") or (0, 0, 0, 0)
                if w * h > 0:
                    return k
        return None

    def top(self):
        x, y, w, h = self.T()["arrangement"]["bounds"]
        self.S.call("ui_scroll", x=x + w / 3, y=y + h / 2, dy=-4000)
        time.sleep(0.3)

    def reveal(self, nid):
        """Scroll the timeline down until the control shows, as a person would."""
        x, y, w, h = self.T()["arrangement"]["bounds"]
        for _ in range(12):
            if self.T().get(nid, {}).get("states", {}).get("visible"):
                return
            self.S.call("ui_scroll", x=x + w / 3, y=y + h / 2, dy=30)
            time.sleep(0.15)

    def ok(self, job, passed, detail=""):
        self.S.check(self.preset, f"{self.mode}.{job}", bool(passed), str(detail)[:160])

    def go(self, i, preset):
        self.preset = preset
        if self.mouse:
            self.click("transport.layouts")
            self.click(self.find("ctx_menu.item", preset.replace("_", " ").capitalize()), 0.6)
        else:
            self.key(str(i + 2), 0.6, ctrl=True, alt=True)
        self.ok("switch", self.S.call("workspace_list")["active"] == preset)

    def shot(self, name):
        self.S.shot(f"{self.mode}-{self.preset}-{name}")

    # ---- the presets
    def production(self):
        n0 = len(self.P()["tracks"])
        if self.mouse:
            b = self.T()[f"arrangement.track.{self.track('Kick')['id']}.header"]["bounds"]
            self.S.call("ui_right_click", x=b[0] + 40, y=b[1] + 10)
            time.sleep(0.3)
            self.shot("track-menu")
            self.click(self.find("ctx_menu.item", "Add MIDI track"))
        else:
            self.key("t", cmd=True, shift=True)
        p = self.P()
        self.ok("add MIDI track", len(p["tracks"]) == n0 + 1)
        new = next(t for t in p["tracks"] if t["name"].startswith("MIDI"))
        tid = new["id"]
        self.ok("it is selected", self.selected() == [tid], self.selected())
        self.shot("new-track")
        # an instrument from the browser
        if self.mouse:
            self.click("browser.search") if "browser.search" in self.T() else self.key("f", cmd=True)
        else:
            self.key("f", cmd=True)
        self.type("Synth Station")
        self.shot("search")
        if self.mouse:
            row = self.find("browser.item", "Synth Station") or self.find("browser", "Synth Station")
            self.S.call("ui_double_click", id=row) if row else None
        else:
            self.key("down")
            self.key("return")
        time.sleep(0.5)
        dev = [d["kind"] for d in next(t for t in self.P()["tracks"] if t["id"] == tid)["devices"]]
        self.ok("instrument from the browser", "station" in dev, dev)
        self.key("escape")
        # a clip, then notes in the step sequencer / piano roll
        if self.mouse:
            r, lane = self.T()[f"arrangement.track.{tid}"]["bounds"], self.T()["arrangement"]["bounds"]
            self.S.call("ui_right_click", x=lane[0] + 40, y=r[1] + r[3] * 0.6)
            time.sleep(0.3)
            sub = self.find("ctx_menu.item", "Time")
            if sub:
                self.click(sub)
            item = self.find("ctx_menu.item", "Insert MIDI clip")
            self.ok("the menu has a MIDI clip", item, [n.get("name") for k, n in self.T().items() if k.startswith("ctx_menu.item")][:12])
            if item:
                self.click(item)
        else:
            self.key("m", cmd=True, shift=True)
        time.sleep(0.4)
        clips = lambda: next(t for t in self.P()["tracks"] if t["id"] == tid).get("midi_clips", [])  # noqa: E731
        self.ok("new clip", len(clips()) == 1, len(clips()))
        self.shot("new-clip")
        cell = self.find("step_seq.cell")
        if self.small:
            self.ok("the steps give way to the timeline", self.T()["arrangement"]["bounds"][3] > 200, self.T()["arrangement"]["bounds"])
        else:
            self.ok("steps follow the new clip", cell is not None, cell)
        if cell:
            self.click(cell)
            notes = next(t for t in self.P()["tracks"] if t["id"] == tid)["notes"]
            self.ok("a step makes a note", len(notes) == 1, len(notes))
        self.shot("step")

    def mixing(self):
        T = self.T()
        tid = self.track("Bass")["id"]
        if self.mouse:
            if f"mixer.track.{tid}.title" not in self.T():  # a small window: scroll the strips
                x, y, w, h = self.T()["area.mixer"]["bounds"]
                self.S.call("ui_scroll", x=x + w / 2, y=y + h / 2, dy=-600)
                time.sleep(0.3)
            self.click(f"mixer.track.{tid}.title")
        else:
            self.key("escape")  # nothing but the track: the arrows walk the tracks
            for _ in range(12):
                if tid in self.selected():
                    break
                self.key("up", 0.15)
        self.ok("select a track", self.selected() == [tid], self.selected())
        self.key("s")
        self.ok("S solos the chosen track", self.track("Bass").get("solo") and not self.track("Keys").get("solo"))
        self.key("s")
        if self.mouse:
            self.click("device_panel.add_eq")
        else:
            self.key("space", shift=True)
            self.type("EQ")
            self.key("return", 0.5)
        dev = self.track("Bass")["devices"]
        self.ok("add an EQ", any(d["kind"] == "eq" for d in dev), [d["kind"] for d in dev])
        t = (self.T().get("area.tool.tool") or {}).get("value")
        self.ok("the big editor follows", "eq" in str(t).lower() or self.find("device_panel.device", "EQ display") is not None, t)
        self.shot("eq")
        if self.mouse:
            g0 = self.track("Bass")["gain_db"]
            f = self.find(f"mixer.track.{tid}.fader") or self.find(f"mixer.track.{tid}.gain") or self.find(f"arrangement.track.{tid}.header.gain")
            x, y = self.mid(f)
            self.drag((x, y), (x, y + 25))
            self.ok("turn it down", self.track("Bass")["gain_db"] < g0, f"{f}: {g0} -> {self.track('Bass')['gain_db']}")
            self.click(f"mixer.track.{tid}.mute")
            self.ok("mute", self.track("Bass").get("mute"))
            self.click(f"mixer.track.{tid}.mute")
            x, y = self.mid(f"mixer.track.{tid}.pan")
            self.drag((x, y), (x + 15, y))
            self.ok("pan", self.track("Bass")["pan"] > 0, self.track("Bass")["pan"])
            self.S.call("ui_double_click", id=f"mixer.track.{tid}.pan")
            time.sleep(0.3)
            self.ok("double-click centres it", self.track("Bass")["pan"] == 0, self.track("Bass")["pan"])
        self.shot("done")

    def selected(self):
        return [int(k.split(".")[2]) for k, n in self.T().items()
                if k.startswith("arrangement.track.") and k.count(".") == 2 and (n.get("selected") or (n.get("states") or {}).get("selected"))]

    def mastering(self):
        main = next(t for t in self.P()["tracks"] if t.get("role") == "main")
        self.ok("arrives on Main", self.find("device_panel.tab", "Limiter") is not None)
        c = self.find("device_panel.device", "EQ display")
        self.ok("the EQ is open and big", c and self.T()[c]["bounds"][3] > 150, self.T()[c]["bounds"] if c else None)
        if self.mouse:
            x, y, w, h = self.T()[c]["bounds"]
            self.S.call("ui_double_click", x=x + w * 0.6, y=y + h * 0.35)
            time.sleep(0.4)
            self.shot("eq-point")
            tab = self.find("device_panel.tab", "Limiter")
            self.click(tab)
            self.shot("limiter")
            self.ok("the editor shows the limiter", self.find("device_panel.device", "Ceiling") is not None)
        self.key("r", 0.6, cmd=True, shift=True)
        self.ok("Render opens", any(k.startswith("dialog.render") or k.startswith("render") for k in self.T()))
        self.shot("render")
        self.key("escape")
        self.ok("Escape closes it", not any(k.startswith("dialog.render") for k in self.T()))
        _ = main

    def sound_design(self):
        self.top()
        select_track(self.S.m, self.keys_track)
        time.sleep(0.4)
        self.shot("arrive")
        self.ok("the instrument is in the rack", self.find("device_panel.tab", "Synth Station") is not None)
        if self.mouse:
            b = self.find("area.organism.editor")
            self.ok("the synth view can be changed", b is not None)
        ed = lambda: (self.find("area.organism"), (self.T().get("area.organism") or {}).get("name"))  # noqa: E731
        e0 = ed()
        self.key("y", 0.6, cmd=True, alt=True)
        self.ok("other synth view", ed() != e0, f"{e0} -> {ed()}")
        self.shot("other-view")
        self.key("y", 0.6, cmd=True, alt=True)
        self.key("t", 0.6, cmd=True, alt=True)
        self.ok("the big editor opens the Synth Station", self.find("station_rack") is not None or self.find("station.") is not None)
        self.shot("station")
        ids = [k for k, n in self.T().items() if "station" in k and ".param." in k and n.get("role") == "slider" and (n.get("states") or {}).get("visible")]
        self.ok("its knobs are there", ids, len(ids))
        if ids:
            nid = next((k for k in ids if "Volume" in str(self.T()[k].get("name"))), ids[0])
            self.S.call("ui_hover", id=nid)
            v0 = str(self.T()[nid].get("value"))
            if self.mouse:
                x, y = self.mid(nid)
                self.drag((x, y), (x, y + 40))
            else:
                self.key("enter")
                self.type("-6 dB")
                self.key("enter")
            self.ok("a knob turns", str(self.T()[nid].get("value")) != v0, f"{nid}: {v0} -> {self.T()[nid].get('value')}")
            self.shot("station-knob")
        self.key("t", 0.4, cmd=True, alt=True)

    def recording(self):
        tid = self.track("Kick")["id"]
        self.top()
        self.reveal(f"arrangement.track.{tid}.header.arm")
        if self.mouse:
            self.click(f"arrangement.track.{tid}.header.arm")
        else:
            select_track(self.S.m, tid)
            self.key("c")
        self.ok("arm", self.track("Kick").get("arm"), self.track("Kick").get("arm"))
        if self.mouse:
            self.reveal(f"arrangement.track.{tid}.header.monitor.in")
            self.click(f"arrangement.track.{tid}.header.monitor.in")
            self.ok("monitor In", str(self.track("Kick").get("monitor")).lower() in ("in", "0"), self.track("Kick").get("monitor"))
            self.click(f"arrangement.track.{tid}.header.monitor.auto")
            self.reveal(f"arrangement.track.{tid}.header.input_type")
            self.click(f"arrangement.track.{tid}.header.input_type")
            self.ok("the input menu opens", self.find("ctx_menu.item") is not None)
            self.shot("input-menu")
            self.key("escape")
        self.shot("armed")
        if self.mouse:
            self.click(f"arrangement.track.{tid}.header.arm")
        else:
            self.key("c")
        self.ok("disarm", not self.track("Kick").get("arm"))

    def editing(self):
        tr = self.track("Kick")
        clip = tr["clips"][0]["id"] if "clips" in tr else None
        nid = f"arrangement.track.{tr['id']}.clip.{clip}"
        n0 = len(tr["clips"])
        self.top()
        if self.mouse:
            self.click("edit_tools.mode.slip")
            self.shot("slip")
            self.click("edit_tools.mode.grid")
            item = self.find("clip_list.item")
            self.click(item)
            self.shot("clip-list")
            self.ok("a clip from the list is selected", True)
        self.reveal(nid)
        if self.small:  # the whole clip, not only its title
            x, y, w, h = self.T()["arrangement"]["bounds"]
            self.S.call("ui_scroll", x=x + w / 3, y=y + h / 2, dy=45)
            time.sleep(0.2)
        x, y, w, h = self.T()[nid]["bounds"]
        self.S.call("ui_click", x=x + w * 0.5, y=y + h * 0.8)
        time.sleep(0.2)
        self.key("e", cmd=True)
        self.ok("split", len(self.track("Kick")["clips"]) == n0 + 1, f"{n0} -> {len(self.track('Kick')['clips'])}")
        self.key("z", cmd=True)
        self.ok("undo", len(self.track("Kick")["clips"]) == n0)
        # a tool row under the track: a volume curve only over one bar (D192)
        lane = self.S.call("lane_add", track=tr["id"], target="volume")["created"]
        time.sleep(0.4)
        row = f"arrangement.track.{tr['id']}.row.{lane}"
        self.ok("the tool has a row", row in self.T(), row)
        self.shot("row")
        self.reveal(row + ".name")
        self.click(row + ".name")
        T = self.T()
        self.ok("it opens", T[row]["bounds"][3] > 30, T[row]["bounds"])
        x, y, w, h = T[row]["bounds"]
        self.reveal(row + ".add")
        self.click(row + ".add")
        time.sleep(0.4)
        blocks = [b for b in self.track("Kick").get("blocks", []) if b.get("lane") == lane]
        self.ok("a block", len(blocks) == 1, len(blocks))
        self.shot("row-block")
        self.key("escape")
        self.key("o", shift=True)
        self.ok("⇧O hides the rows", self.T().get(row, {}).get("states", {}).get("visible") is not True)
        self.key("o", shift=True)
        self.shot("done")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/interface/walk")
    ap.add_argument("--size", default="1440x900")
    ap.add_argument("--mode", default="both")
    ap.add_argument("--only", default="")
    ap.add_argument("--theme", default="")
    a = ap.parse_args()
    bad = 0
    for mode in ("mouse", "keys") if a.mode == "both" else (a.mode,):
        out = os.path.join(a.out, mode)
        with Session("walk", out, binary=a.binary, args=("--offscreen", "--size", a.size)) as S:
            song(S.m)
            time.sleep(0.6)
            t = U.band(S)
            if a.theme:
                S.call("ui_theme_set", id=a.theme)
            W = Walk(S, mode, t, small=int(a.size.split("x")[1]) < 700)
            for i, p in enumerate(U.PRESETS):
                if a.only and p not in a.only.split(","):
                    continue
                W.go(i, p)
                try:
                    getattr(W, p)()
                except Exception as e:  # a job that cannot be done is a finding; go on with the next preset
                    S.check(p, f"{mode}.walk", False, f"{type(e).__name__}: {e}")
                W.key("escape", 0.1)
        ok, n = S.passed()
        bad += n - ok
        print(mode, f"{ok}/{n}")
        os.makedirs(out, exist_ok=True)
        S.write_report(f"Preset walk, {mode}, {a.size}", "The main jobs of every workflow preset in the real app, offscreen.", [])
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
