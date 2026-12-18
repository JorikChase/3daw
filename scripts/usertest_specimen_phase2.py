#!/usr/bin/env python3
"""D164/D165 phase 2 (and D177 J5): the Specimen's three looks edit the real device -> docs/tests/specimen-phase2/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window renders
for screenshots but never comes to the front; nothing is played). Every gesture goes through the
OS input queue (ui_click / ui_key) and every edit is checked on the device params and the undo
history:

  1. J5: with an audio track selected and no Specimen, the Lab's "Add a Specimen" makes a MIDI
     track with the Specimen on it, in one undo step;
  2. the classic Lab's look chips open Observatory; a gene's seal locks it (the device's Gene
     Locks param, one undo step; undo takes it back);
  3. Observatory's route grid lays a route (Velocity -> Cutoff) into route slot params, one step;
     a second click removes it;
  4. Learn: Drop learns the selected audio clip (here the project's only one, its fallback): the sample (DNA edits change, one step,
     History "learn_specimen");
  5. Athanor: a herb moves the genome along its branch (one step), Bottle stores a snapshot slot;
  6. Greenhouse's genome and every look's screens render (shots).

    python3 -I scripts/usertest_specimen_phase2.py [--bin zig-out/bin/3daw]
"""
import argparse, os, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, select_track, select_clip  # noqa: E402
from theme_shots import synth, write_wav, Q  # noqa: E402

S_LOCKS, S_DNA0 = 39, 27
ROUTE0 = 58  # core.fx.specimen.route0 (16 slots of source, gene, depth)
VIAL0, SEAL0, ROUTE_ID0, HERB0, SAMPLE, BOTTLE, SRC0 = 8, 20, 32, 152, 164, 167, 210
LOOK0 = 248


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/specimen-phase2")
    a = ap.parse_args()
    findings = [
        "Locks, routes, learning, herbs, stirring, emptying and bottling now edit the Specimen itself (device params and snapshot slots): each click is one undo step with its own History name, saved with the project and synced like any device edit.",
        "Routes v2 are 16 slots of (source, gene, depth) after the stars (params 58-105; devices now hold 128 params, projects saved with 64 load unchanged). The DSP applies them per note on the 16-sample control grid; a Specimen without a route skips routing and renders bit-identically (fingerprint test).",
        "Learning reads the sample's summary analysis (level, crest, transients, length, spectral centroid, 8 bands) and fits the 12 genes with a deterministic heuristic; Observatory and Greenhouse apply the fit in one go, Athanor pours it in and lets you stir toward it.",
        "The classic Lab stays the default; its look chips open Observatory, Greenhouse or Athanor, and the study strip's '< Classic' goes back. Which look is the default is Jorik's pick.",
        "Still prototype state (not yet device or project state): the rack screen, the brew map's path drawing and the journey steps.",
    ]
    with Session("specimen-phase2", a.out, a.bin, args=("--offscreen",)) as S:
        run(S)
    return S.write_report(
        "D164/D165 phase 2: the Specimen's looks edit the real device",
        "Song: an audio track with a plucked sample clip; the Specimen is added from the Lab (J5). Every input goes through the OS event queue; every edit is read back from the project and the undo history.",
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
            return
        b = t[id_]["bounds"]
        m.call("ui_click", x=b[0] + b[2] / 2, y=b[1] + b[3] / 2)
        time.sleep(0.25)

    def undo_steps():
        return m.call("history_get").get("undo_steps") or 0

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

    def specimen():
        pj = m.call("project_get")
        for t in pj.get("tracks", []):
            for d in t.get("devices", []):
                if d.get("kind") == "specimen":
                    return t, d
        return None, None

    def params(d):
        for k in ("params", "fx"):
            if isinstance(d.get(k), list):
                return d[k]
        return []

    # ---- the song: an audio track with a sample clip
    tmp = tempfile.mkdtemp(prefix="3daw-sp2-")
    wav = os.path.join(tmp, "pluck.wav")
    write_wav(wav, synth("bass", seconds=2.0))
    media = None
    for _ in range(8):  # the UI thread can be busy right after launch: retry a Busy answer
        try:
            media = m.call("media_import", path=wav)["media"]
            break
        except RuntimeError as e:
            if "Busy" not in str(e):
                raise
            time.sleep(1.5)
    audio = m.call("track_add", name="Pluck", color=0xC9963A)["created"]
    clip = m.call("clip_add", track=audio, media=media, start=0, length=4 * Q, name="pluck")["created"]
    m.call("workspace_switch", name="alien_studio")
    select_track(m, audio)
    time.sleep(0.3)
    m.call("ui_key", key="y", cmd=True, alt=True)
    time.sleep(0.5)

    # ---- 1. J5: Add a Specimen with an audio track selected
    t = tree()
    S.check("j5", "add.shown", "lab.add" in t, "the Lab offers 'Add a Specimen'")
    u0 = undo_steps()
    click("lab.add")
    time.sleep(0.4)
    tr, dev = specimen()
    S.check("j5", "midi_track_made", tr is not None and tr.get("kind") == "midi", f"Specimen on track {tr and tr.get('name')} ({tr and tr.get('kind')})")
    S.check("j5", "one_step", undo_steps() == u0 + 1, f"undo steps {u0} -> {undo_steps()}")
    S.shot("j5-specimen-added")
    if dev is None:
        return
    # ---- 2. Observatory: seal a gene (the Lab's area maximised for the shots, as a user would)
    click("lab.proto.248")
    def find_area(n):
        if n.get("editor") == "specimen_lab":
            return n.get("id")
        for k in n.get("children") or []:
            r = find_area(k)
            if r:
                return r
        return None
    area = find_area(m.call("area_list").get("root") or {})
    S.shot("observatory-genome-in-place")
    if area:
        m.call("area_set", area=area, action="maximize")
        time.sleep(0.4)
    v = lab()
    S.check("looks", "observatory.open", v.get("proto") == 1, f"proto {v.get('proto')}")
    S.shot("observatory-genome")
    u1 = undo_steps()
    click(f"lab.proto.{SEAL0 + 1}")
    _, dev = specimen()
    locks = int(round(params(dev)[S_LOCKS])) if params(dev) else -1
    S.check("seal", "locks_param", locks >= 0 and (locks >> 1) & 1 == 1, f"Gene Locks = {locks}")
    S.check("seal", "one_step", undo_steps() == u1 + 1, f"undo steps {u1} -> {undo_steps()}")
    m.call("project_undo")
    time.sleep(0.3)
    _, dev = specimen()
    locks2 = int(round(params(dev)[S_LOCKS])) if params(dev) else -1
    S.check("seal", "undo", locks2 >= 0 and (locks2 >> 1) & 1 == 0, f"after undo Gene Locks = {locks2}")
    # ---- 3. Observatory network: lay and remove a route
    click("lab.proto.2")
    click(f"lab.proto.{SRC0 + 2}")
    u2 = undo_steps()
    click(f"lab.proto.{ROUTE_ID0 + 2 * 12 + 10}")
    _, dev = specimen()
    pr = params(dev)
    slot = next((k for k in range(16) if len(pr) > ROUTE0 + k * 3 + 2 and round(pr[ROUTE0 + k * 3]) == 3 and round(pr[ROUTE0 + k * 3 + 1]) == 10 and pr[ROUTE0 + k * 3 + 2] != 0), None)
    S.check("route", "laid", slot is not None, f"route slot {slot} = Velocity -> Cutoff")
    S.check("route", "one_step", undo_steps() == u2 + 1, f"undo steps {u2} -> {undo_steps()}, History '{head_label()}'")
    S.shot("observatory-network-route")
    click(f"lab.proto.{ROUTE_ID0 + 2 * 12 + 10}")
    _, dev = specimen()
    pr = params(dev)
    gone = all(not (round(pr[ROUTE0 + k * 3]) == 3 and round(pr[ROUTE0 + k * 3 + 1]) == 10 and pr[ROUTE0 + k * 3 + 2] != 0) for k in range(16)) if len(pr) > ROUTE0 + 47 else False
    S.check("route", "removed", gone, "a second click removes it")
    click(f"lab.proto.{ROUTE_ID0 + 2 * 12 + 10}")  # lay it again for the shots
    # ---- 4. learn the sample
    click("lab.proto.0")
    # no clip selected here (the Alien Studio has no arrangement): the Lab learns the project's first audio clip
    click("lab.proto.3")
    _, dev = specimen()
    before = list(params(dev)[S_DNA0:S_DNA0 + 12])
    u3 = undo_steps()
    click(f"lab.proto.{SAMPLE}")
    _, dev = specimen()
    after = list(params(dev)[S_DNA0:S_DNA0 + 12])
    S.check("learn", "dna_changed", before != after, f"DNA edits {['%.2f' % x for x in before]} -> {['%.2f' % x for x in after]}")
    S.check("learn", "one_step", undo_steps() == u3 + 1 and head_label() != "?", f"undo steps {u3} -> {undo_steps()}, History '{head_label()}'")
    S.shot("observatory-learn")
    # ---- 5. Athanor: a herb, bottling
    click(f"lab.proto.{LOOK0 + 2}")
    _, dev = specimen()
    before = list(params(dev)[S_DNA0:S_DNA0 + 12])
    u4 = undo_steps()
    click(f"lab.proto.{HERB0 + 3}")
    _, dev = specimen()
    after = list(params(dev)[S_DNA0:S_DNA0 + 12])
    S.check("brew", "herb_moves_genome", before != after and undo_steps() == u4 + 1, f"undo steps {u4} -> {undo_steps()}, History '{head_label()}'")
    slots0 = sum(1 for s_ in (dev.get("slots") or []) if s_.get("used")) if isinstance(dev.get("slots"), list) else None
    click(f"lab.proto.{BOTTLE}")
    _, dev = specimen()
    slots1 = sum(1 for s_ in (dev.get("slots") or []) if s_.get("used")) if isinstance(dev.get("slots"), list) else None
    S.check("brew", "bottle_stores_slot", undo_steps() == u4 + 2 and (slots0 is None or slots1 == slots0 + 1), f"slots used {slots0} -> {slots1}, undo steps {undo_steps()}")
    S.shot("athanor-brew")
    for k, name in [(0, "athanor-genome"), (1, "athanor-helix"), (2, "athanor-network")]:
        click(f"lab.proto.{k}")
        S.shot(name)
    # ---- 6. Greenhouse
    click(f"lab.proto.{LOOK0 + 1}")
    for k, name in [(0, "greenhouse-genome"), (1, "greenhouse-helix"), (2, "greenhouse-network")]:
        click(f"lab.proto.{k}")
        S.shot(name)
    click("lab.proto.251")  # < Classic
    S.check("looks", "classic_back", lab().get("proto") is None or lab().get("proto") == 0, f"lab value {list(lab().keys())[:4]}")


if __name__ == "__main__":
    sys.exit(main())
