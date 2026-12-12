#!/usr/bin/env python3
"""D142 Specimen Lab: user test over MCP -> docs/tests/specimen/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front; file dialogs on the stub) in the Alien Studio, swaps
the synth area to the Specimen Lab (⌘⌥Y) and grows a sound the way the browser prototype did, with
every gesture through the OS input queue (ui_click / ui_drag / ui_key):

  1. Branches by Velocity, Atonality up, a star switched on, moved and its range ring dragged
     wider, a gene edited in the Oscillator & FM band (bands open one at a time) and one locked;
  2. each change heard: a 4-bar MIDI phrase rendered offline (render_offline) after each step,
     the render different from the one before, the same twice in a row (D125 seeds), never louder
     than -1 dBFS;
  3. a snapshot slot stored, Breed (one undo step, a new partner in Seed B), the slot recalled:
     the render is bit-identical to the stored sound again;
  4. Export (.specimen.json through the save dialog), a change, Import: the sound is back, in one
     undo step that ⌘Z takes away; a patch file from the browser prototype imports too;
  5. REC arms the Specimen's track and starts the transport recording; REC again stops it.

    python3 -I scripts/usertest_specimen.py [--bin zig-out/bin/3daw]
"""
import argparse, json, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q, select_track  # noqa: E402
from usertest_render import read_wav  # noqa: E402

BARS = 4


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/specimen")
    a = ap.parse_args()
    findings = [
        "The Lab's controls are Specimen params (Atonality, Branches, Grow All, 12 DNA edits, gene locks, two stars) plus six snapshot slots on the device: every gesture is one R27 undo step, saved with the project, automatable where it makes sense, and played the same by the engine, offline renders and the CLAP build (D125/D128). A Specimen saved before D142 sounds bit-identical (a fingerprint test pins it).",
        "Not ported, by design: the prototype's own master bus (chorus, reverb, limiter; 3DAW has its own devices), per-branch tuning and scales (a key plays its own pitch here), star note triggers and bond graphs (3MAGIC sources do sequencing), the audio-to-genome match mode, and its 40-step undo stack (R27 replaces it).",
        "Breeding here is deterministic (the same Specimen always breeds the same child; the prototype used unseeded randomness) so a session replays exactly.",
    ]
    with Session("specimen", a.out, a.bin, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "D142 Specimen Lab",
        f"Song: one MIDI track Alien with a Specimen and a {BARS}-bar phrase (C3 E3 G3 B3 C4 at velocities 0.2 to 1.0, one note per beat) at 120 BPM, in the Alien Studio with the synth area swapped to the Specimen Lab. Every input goes through the OS event queue; every sound check is an offline render of bars 1 to {BARS}.",
        findings)


def run(S):
    m = S.m
    m.call("workspace_switch", name="alien_studio")
    t = m.call("track_add", name="Alien", kind="midi")["created"]
    dev = m.call("instrument_set", track=t, kind="specimen")["created"]
    clip = m.call("midi_clip_add", track=t, start=0, length=BARS * 4 * Q, name="phrase")["created"]
    keys = [48, 52, 55, 59, 60]
    notes = []
    for i in range(BARS * 4):
        notes.append({"key": keys[i % len(keys)], "tick": i * Q, "length": Q * 3 // 4, "velocity": 0.2 + 0.8 * (i % 5) / 4})
    m.call("notes_add", clip=clip, notes=notes)
    select_track(m, t)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.4)
    tree = S.tree()
    if "lab" not in tree:
        m.call("area_set", area="organism", action="swap")
        time.sleep(0.4)
        tree = S.tree()
        S.check("open", "lab.shortcut", False, "⌘⌥Y did not swap the synth area (area_set swap used)")
    else:
        S.check("open", "lab.shortcut", True, "⌘⌥Y swapped the Organism area to the Specimen Lab")
    lab = (tree.get("lab") or {}).get("value") or {}
    S.check("open", "lab.device", lab.get("device") == dev, f"the Lab edits the Specimen on the selected track: {lab}")
    S.shot("lab")

    def val(id_):
        return (S.tree().get(id_) or {}).get("value") or {}

    def mid(id_):
        b = S.tree()[id_]["bounds"]
        return b[0] + b[2] / 2, b[1] + b[3] / 2

    def click(id_, **mods):
        x, y = mid(id_)
        if mods:
            m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x, "y": y}, "modifiers": mods, "steps": 1})
        else:
            m.call("ui_click", x=x, y=y)
        time.sleep(0.25)

    def drag(id_, dx, dy, from_frac=None):
        b = S.tree()[id_]["bounds"]
        x = b[0] + b[2] * (from_frac if from_frac is not None else 0.5)
        y = b[1] + b[3] / 2
        m.call("ui_drag", **{"from": {"x": x, "y": y}, "to": {"x": x + dx, "y": y + dy}})
        time.sleep(0.3)

    def depth():
        # every undo step is one node of the history graph (a coalesced drag amends its node)
        return len(m.call("history_get", all=True).get("nodes") or [])

    def device():
        p = m.call("project_get")
        for tr in p["tracks"]:
            for d in tr.get("devices", []):
                if d["id"] == dev:
                    return d
        return {}

    n_render = [0]

    def render(name):
        n_render[0] += 1
        f = os.path.join(S.scratch, f"{n_render[0]:02d}-{name}.wav")
        m.call("render_offline", start=0, end=BARS * 4 * Q, path=f)
        _, ch = read_wav(f)
        time.sleep(0.1)
        return ch

    def same(a, b):
        return all(len(x) == len(y) and all(p == q for p, q in zip(x, y)) for x, y in zip(a, b))

    def peak_db(ch):
        pk = max(max(abs(s) for s in c) for c in ch)
        return 20 * math.log10(pk) if pk > 0 else -999

    def rms_db(ch):
        n = sum(len(c) for c in ch)
        e = sum(s * s for c in ch for s in c)
        return 10 * math.log10(e / n) if e > 0 else -999

    def heard(step, name, prev):
        x = render(name)
        S.check(step, "render.audible", rms_db(x) > -60, f"RMS {rms_db(x):.1f} dBFS, peak {peak_db(x):.1f} dBFS")
        S.check(step, "render.not_clipping", peak_db(x) <= -1, f"peak {peak_db(x):.1f} dBFS")
        if prev is not None:
            S.check(step, "render.changed", not same(x, prev), "the render differs from the step before")
        return x

    base = heard("start", "default", None)
    again = render("default-again")
    S.check("start", "render.deterministic", same(base, again), "two renders of the same Specimen are bit-identical (D125)")

    # ---------------------------------------------------------------- 1. grow it
    d0 = depth()
    click("lab.mode.2")
    S.check("branches", "mode.velocity", (val("lab").get("branches") == "Velocity"), f"Branches: {val('lab').get('branches')}")
    b = S.tree()["lab.macro.0"]["bounds"]
    m.call("ui_drag", **{"from": {"x": b[0] + 1, "y": b[1] + b[3] / 2}, "to": {"x": b[0] + b[2] * 0.6, "y": b[1] + b[3] / 2}})
    time.sleep(0.3)
    at = val("lab").get("atonality", 0)
    S.check("branches", "atonality.dragged", abs(at - 0.6) < 0.03, f"Atonality {at:.3f}")
    S.check("branches", "history.one_step_each", depth() == d0 + 2, f"undo depth {d0} -> {depth()} (mode click + one Atonality drag)")
    grown = heard("branches", "velocity-atonality", base)
    S.shot("branches-atonality")

    click("lab.star_on.0")
    S.check("star", "star.on", val("lab.star.0").get("on") is True, f"star 1: {val('lab.star.0')}")
    # move the star onto the ring of branches, then widen its range ring
    sx, sy = mid("lab.star.0")
    bx, by = mid("lab.branch.00")
    m.call("ui_drag", **{"from": {"x": sx, "y": sy}, "to": {"x": bx + 6, "y": by + 30}})
    time.sleep(0.3)
    st = val("lab.star.0")
    S.check("star", "star.moved", abs(st.get("angle", 0) - 90) < 15, f"star 1 now at {st.get('angle', 0):.0f}°, distance {st.get('distance', 0):.2f}")
    r0 = val("lab.ring.0").get("range", 0)
    d1 = depth()
    drag("lab.ring.0", 60, 0)
    r1 = val("lab.ring.0").get("range", 0)
    S.check("star", "ring.dragged_wider", r1 > r0 + 0.3, f"range ring {r0:.2f} -> {r1:.2f}")
    S.check("star", "ring.one_step", depth() == d1 + 1, f"undo depth {d1} -> {depth()}")
    S.shot("star-range-ring")
    starred = heard("star", "star", grown)

    click("lab.band.1")
    S.check("dna", "band.disclosure", "lab.gene.07" in S.tree() and "lab.gene.00" not in S.tree(), "Oscillator & FM open, Envelope & Motion folded")
    g = S.tree()["lab.gene.07"]["bounds"]
    m.call("ui_drag", **{"from": {"x": g[0] + g[2] / 2, "y": g[1] + g[3] / 2}, "to": {"x": g[0] + g[2] * 0.85, "y": g[1] + g[3] / 2}})
    time.sleep(0.3)
    e = val("lab.gene.07").get("edit", 0)
    S.check("dna", "gene.edited", abs(e - 0.7) < 0.05, f"FM Index edit {e:+.2f}")
    click("lab.lock.06")
    S.check("dna", "gene.locked", val("lab.gene.06").get("locked") is True, "FM Ratio locked (L)")
    S.shot("dna-band")
    edited = heard("dna", "dna", starred)

    # ---------------------------------------------------------------- 3. slots and breeding
    click("lab.slot.0")
    S.check("slots", "slot.stored", val("lab.slot.0").get("used") is True, "slot 1 stored")
    d2 = depth()
    sb0 = val("lab").get("seed_b")
    click("lab.act.breed")
    lv = val("lab")
    S.check("breed", "breed.one_step", depth() == d2 + 1, f"undo depth {d2} -> {depth()}")
    S.check("breed", "breed.new_partner", lv.get("seed_b") != sb0, f"Seed B {sb0} -> {lv.get('seed_b')}")
    S.check("breed", "breed.lock_kept", val("lab.gene.06").get("locked") is True, "the FM Ratio lock survives breeding")
    child = heard("breed", "bred", edited)
    S.shot("bred")
    click("lab.slot.0")
    back = render("slot-recalled")
    S.check("slots", "slot.recall_bit_identical", same(back, edited), "slot 1 recalled: the render equals the stored sound sample for sample")
    S.check("slots", "slot.saved_in_device", bool((device().get("slots") or [None])[0]), "the slot is in the project (project_get device.slots)")

    # ---------------------------------------------------------------- 4. export / import
    f = os.path.join(S.scratch, "grown")
    m.call("dialog_answer", paths=[f])
    click("lab.act.export")
    fn = f + ".specimen.json"
    ok = os.path.exists(fn)
    doc = json.load(open(fn)) if ok else {}
    S.check("file", "export.written", ok and doc.get("format") == "3daw-specimen", f"{os.path.basename(fn)}: format {doc.get('format')}, {len(doc.get('params', {}))} params, slots {[s is not None for s in doc.get('slots', [])]}")
    S.data["specimen_json_params"] = {k: v for k, v in list(doc.get("params", {}).items())[24:40]}
    click("lab.mode.0")
    click("lab.slot.0", shift=True)
    d3 = depth()
    m.call("dialog_answer", paths=[fn])
    click("lab.act.import")
    S.check("file", "import.one_step", depth() == d3 + 1, f"undo depth {d3} -> {depth()}")
    S.check("file", "import.restored", val("lab").get("branches") == "Velocity", f"Branches back to {val('lab').get('branches')}")
    imp = render("imported")
    S.check("file", "import.same_sound", same(imp, edited), "the imported Specimen renders exactly as the exported one")
    m.call("project_undo")
    time.sleep(0.3)
    S.check("file", "import.undo", val("lab").get("branches") == "Off", f"⌘Z: Branches {val('lab').get('branches')}")
    proto = os.path.join(S.scratch, "from-browser.specimen.json")
    json.dump({"v": 1, "engine": {"seedHash": 0xB40E, "bulbMode": "KEY RANGE", "atonality": 0.22, "growAll": 0.42,
                                  "seed": {"atk": 0.01, "dec": 0.72, "harm": 0.65, "fmRatio": 0.72, "fmIndex": 0.78, "cutoff": 0.86, "res": 0.35},
                                  "chromLocks": {"env": True}, "geneLocks": {}, "branches": []},
               "stars": [{"x": -1.72, "y": 0.96, "sigType": "SINE", "targetParam": "CUTOFF", "rate": 0.75, "range": 1.05, "enabled": True}]},
              open(proto, "w"))
    m.call("dialog_answer", paths=[proto])
    click("lab.act.import")
    lv = val("lab")
    S.check("file", "prototype.imported", lv.get("seed_a") == 0xB40E % 10000 and lv.get("branches") == "Key range", f"seed #{lv.get('seed_a')}, Branches {lv.get('branches')}, locks {lv.get('locks')}")
    S.shot("imported-prototype")
    heard("file", "prototype", imp)

    # ---------------------------------------------------------------- 5. REC
    click("lab.act.rec")
    S.flush(4800)  # the headless engine (--no-audio) picks the transport up when advanced
    st = m.call("status_get")
    armed = any(tr["id"] == t and tr.get("arm") for tr in m.call("project_get")["tracks"])
    S.check("rec", "rec.arms_and_records", armed and bool(st.get("recording")), f"track armed {armed}, recording {st.get('recording')}")
    click("lab.act.rec")
    S.flush(4800)
    S.check("rec", "rec.stops", not m.call("status_get").get("recording"), "REC again stops")


if __name__ == "__main__":
    sys.exit(main())
