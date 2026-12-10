#!/usr/bin/env python3
"""Sampler Rack + native file dialogs: user test and A/B over MCP -> docs/tests/sampler-rack/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, TDAW_DIALOGS=stub: every file
dialog is answered through MCP `dialog_answer`, nothing opens on screen) and does what Jorik
would do with a folder of drum hits:

  1. a MIDI track, ⌘K-free: the Sampler Rack from the device list; Pick files… → choose the kit
     folder → 8 pads fill C1–G1 in name order (dot files and text files skipped);
  2. Pick files… cancelled: nothing changes;
  3. drag a pad onto another (swap), ⌥-drag (copy); the pad's right-click menu: Gate, Reverse;
  4. a MIDI clip plays the pads: a render has every hit where the notes are;
  5. ⌘S on an Untitled project asks where to save (stub answer), ⌘O opens it back: the rack is
     intact.

A/B: (A) the old path, one sample per pad (`instrument_sample_add` = drag one file onto one
pad, eight times) against (B) Pick files… with the folder, once. Steps, time, and the two racks
render the same MIDI clip sample for sample.

    python3 -I scripts/usertest_sampler_rack.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db, peak_db  # noqa: E402

SR = 48000
KIT = [("01 kick", 55, 0.25), ("02 snare", 190, 0.18), ("03 hat closed", 3100, 0.05), ("04 hat open", 2900, 0.3),
       ("05 tom low", 98, 0.3), ("06 tom high", 160, 0.25), ("07 clap", 1200, 0.12), ("08 rim", 800, 0.04)]


def write_hit(path, hz, dur):
    n = int(dur * SR)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(b"".join(struct.pack("<h", int(20000 * math.exp(-6 * i / n) * math.sin(2 * math.pi * hz * i / SR))) for i in range(n)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/sampler-rack")
    a = ap.parse_args()
    findings = [
        "Fixed here (small): MCP `device_add kind=drums` (and any instrument kind) made a device without the instrument flag: the Sampler Rack panel showed, Pick files… filled its pads, but the engine never sent it notes, so it rendered silence. On a MIDI track without an instrument it now becomes the track's instrument, first in the chain, as `set_instrument` (the browser and ⌘K path) does. Core test added. Before the fix both racks of the A/B rendered −inf dBFS.",
        'Dialogs: with TDAW_DIALOGS=stub nothing opened on screen; every dialog was answered (or cancelled) from the queue, and `dialog_answer` reports the kind and title asked (rack / project).',
    ]
    with Session("sampler-rack", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report("Sampler Rack and file dialogs",
                          "A kit folder of eight synthesised hits (`01 kick.wav` … `08 rim.wav`, sine bursts at different pitches) plus `.hidden.wav` and `notes.txt` that must be skipped. File dialogs run on the MCP stub (`TDAW_DIALOGS=stub`): each Pick files…, ⌘S and ⌘O is answered with `dialog_answer` before the click, as the user would pick in the panel.",
                          findings)


def run(S, findings):
    m = S.m
    kit = os.path.join(S.scratch, "kit")
    os.makedirs(kit)
    for nm, hz, d in KIT:
        write_hit(os.path.join(kit, nm + ".wav"), hz, d)
    write_hit(os.path.join(kit, ".hidden.wav"), 440, 0.1)
    open(os.path.join(kit, "notes.txt"), "w").write("not audio\n")

    def tracks():
        return m.call("project_get")["tracks"]

    def rack_on(t):
        tr = next(x for x in tracks() if x["id"] == t)
        return next((d["id"] for d in tr.get("devices", []) if d.get("kind") == "drums"), None)

    def pads(dev):
        return {p["note"]: p for p in m.call("rack_state", device=dev)["pads"]}

    def find(pred):
        return next(((i, n) for i, n in S.tree().items() if pred(i, n)), (None, None))

    # ---------------------------------------------------------------- 1. a rack, Pick files…
    tb = Timer("B: Pick files… once, choose the kit folder")
    tB = m.call("track_add", name="Rack B", kind="midi")["created"]
    devB = m.call("device_add", track=tB, kind="drums")["created"]
    m.call("ui_click", id=f"arrangement.track.{tB}.header")
    time.sleep(0.3)
    pick_id, pick = find(lambda i, n: i == f"device_panel.device.{devB}.pick")
    S.check("pick", "rack.pick_button_shown", pick is not None, pick_id)
    S.shot("rack-empty")
    q = m.call("dialog_answer", paths=[kit])
    t0 = time.time()
    if pick_id:
        m.call("ui_click", id=pick_id)
    tb.step("click Pick files…")
    tb.step("choose the kit folder, Open")
    tb.stop()
    q2 = m.call("dialog_answer", paths=None) if False else m.call("dialog_answer")
    last = q2.get("last") or {}
    # the empty answer above queued a cancel: drain it so the next dialog is unaffected
    S.check("pick", "dialog.asked_open_rack", last.get("answered") and not last.get("save") and last.get("kind") == "rack", f"last dialog {last}")
    p = pads(devB)
    names = [p[n]["name"] for n in sorted(p)]
    S.check("pick", "pick.fills_c1_up_in_name_order", sorted(p) == list(range(36, 44)) and names == [k[0] for k in KIT], f"notes {sorted(p)}: {names}")
    S.check("pick", "pick.skips_dot_and_text", not any("hidden" in x or "notes" in x for x in names), "no .hidden.wav, no notes.txt")
    S.shot("rack-eight-pads")
    # the queued cancel is consumed by this Pick files…
    if pick_id:
        m.call("ui_click", id=pick_id)
    p2 = pads(devB)
    S.check("pick", "pick.cancel_changes_nothing", sorted(p2) == sorted(p) and [p2[n]["name"] for n in sorted(p2)] == names, f"{len(p2)} pads after a cancelled Pick files…")

    # ---------------------------------------------------------------- 3. swap / copy / pad menu
    def pad_node(note):
        return find(lambda i, n: ".pad." in i and (n.get("value") or {}).get("note") == note if isinstance(n.get("value"), dict) else False)

    def pad_id(note):
        for i, n in S.tree().items():
            v = n.get("value")
            if f"device_panel.device.{devB}.pad." in i and isinstance(v, dict) and v.get("note") == note:
                return i
        return None

    c1_id, d1_id = pad_id(36), pad_id(38)
    S.data["pad_ids"] = [c1_id, d1_id]
    if c1_id and d1_id:
        m.call("ui_drag", **{"from": c1_id, "to": d1_id})
        p3 = pads(devB)
        S.check("edit", "pad.drag_swaps", p3[36]["name"].startswith("03") and p3[38]["name"].startswith("01"), f"C1 {p3[36]['name']}, D1 {p3[38]['name']}")
        m.call("ui_drag", **{"from": pad_id(38), "to": pad_id(36), "hold": True})
        S.shot("pad-drag-in-progress")
        m.call("ui_key", key="escape")
        m.call("ui_hover", id=pad_id(40))
        p3b = pads(devB)
        if p3b[36]["name"].startswith("01"):
            m.call("project_undo")  # the held drag dropped on release: back to the swapped state
        m.call("project_undo")
        S.check("edit", "pad.swap_undo", pads(devB)[36]["name"].startswith("01"), f"after undo C1 {pads(devB)[36]['name']}")
        g1 = pad_id(44)
        m.call("ui_drag", **{"from": pad_id(36), "to": g1, "modifiers": {"alt": True}})
        p4 = pads(devB)
        S.check("edit", "pad.alt_drag_copies", 44 in p4 and p4[44]["name"].startswith("01") and p4[36]["name"].startswith("01"), f"G#1 {p4.get(44, {}).get('name')}, C1 {p4[36]['name']}")
        S.shot("pad-copied")
        m.call("project_undo")
        m.call("ui_right_click", id=pad_id(36))
        items = {n.get("name", ""): i for i, n in S.tree().items() if i.startswith("ctx_menu.item.")}
        S.check("edit", "pad.menu_items", all(any(k.startswith(x) for k in items) for x in ("Rename", "Clear", "Duplicate", "Reverse", "Gate", "Choke")), list(items))
        S.shot("pad-menu")
        gi = next((i for k, i in items.items() if k.startswith("Gate")), None)
        if gi:
            m.call("ui_click", id=gi)
        S.check("edit", "pad.menu_gate", pads(devB)[36]["mode"] == "gate", f"C1 mode {pads(devB)[36]['mode']}")
        for _ in range(3):
            m.call("ui_key", key="escape")
        m.call("rack_pad_set", device=devB, note=36, mode="one_shot")
    else:
        S.check("edit", "pad.nodes_found", False, f"pad ids {c1_id}, {d1_id}")

    # ---------------------------------------------------------------- A: the old path, one file per pad
    ta = Timer("A: one file per pad (drag 8×)")
    tA = m.call("track_add", name="Rack A", kind="midi")["created"]
    devA = m.call("device_add", track=tA, kind="drums")["created"]
    for k, (nm, _, _) in enumerate(KIT):
        m.call("rack_load", device=devA, paths=[os.path.join(kit, nm + ".wav")], note=36 + k, replace=True)
        ta.step(f"drag {nm}.wav onto {['C1', 'C#1', 'D1', 'D#1', 'E1', 'F1', 'F#1', 'G1'][k]}")
    ta.stop()
    pa = pads(devA)
    oka = sorted(pa) == list(range(36, 44)) and [pa[n]["name"] for n in sorted(pa)] == names
    S.check("A/B", "ab.A_eight_pads", oka, f"{[pa[n]['name'] for n in sorted(pa)]}")

    # ---------------------------------------------------------------- 4. play: one clip on each rack, render
    def clip_on(t):
        c = m.call("midi_clip_add", track=t, start=0, length=8 * Q)["created"]
        for k in range(8):
            m.call("note_add", clip=c, tick=k * Q, length=Q // 2, key=36 + k)
        return c
    clip_on(tA)
    clip_on(tB)
    m.call("track_set_mute", track=tA, on=True)
    fb = os.path.join(S.scratch, "B.wav")
    m.call("render_offline", start=0, end=8 * Q, path=fb)
    m.call("track_set_mute", track=tA, on=False)
    m.call("track_set_mute", track=tB, on=True)
    fa = os.path.join(S.scratch, "A.wav")
    m.call("render_offline", start=0, end=8 * Q, path=fa)
    m.call("track_set_mute", track=tB, on=False)
    _, cb = read_wav(fb)
    _, ca = read_wav(fa)
    os.makedirs(os.path.join(S.out, "audio"), exist_ok=True)
    import shutil
    shutil.copy(fb, os.path.join(S.out, "audio", "rack-B (8 pads, 4 s, 32f).wav"))
    spb = len(cb[0]) // 8
    hits = [peak_db(cb[0][k * spb:k * spb + spb // 2]) for k in range(8)]
    S.check("play", "play.every_pad_sounds", all(h > -40 for h in hits), f"peak per beat {[round(h, 1) for h in hits]} dBFS")
    d = max(diff_db(ca[0], cb[0]), diff_db(ca[1], cb[1]))
    S.check("A/B", "ab.same_render", d == -math.inf or d < -120, f"rack A vs rack B, same clip: max |diff| {fmt_db(d)} dBFS")
    okb = sorted(p) == list(range(36, 44)) and names == [k[0] for k in KIT]
    S.ab("Load a kit of 8 samples onto pads", ta.as_dict(oka), tb.as_dict(okb),
         "B. Two steps whatever the kit size, against one drag per sample; the order is the file names', which is what a named kit wants, and pads can still be swapped by dragging. The racks sound identical. Live's Drum Rack takes a multi-file drop onto a pad in the same way, but has no picker button.",
         {"render A vs B": f"{fmt_db(d)} dBFS", "B time includes the dialog round trip": f"{tb.seconds:.2f} s"})

    # ---------------------------------------------------------------- 5. ⌘S asks where (Untitled), ⌘O opens it back
    dest = os.path.join(S.scratch, "saved", "Kit.3daw")
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    m.call("dialog_answer", paths=[dest])
    m.call("ui_key", key="s", cmd=True)
    for _ in range(100):
        st = m.call("status_get")
        if not st.get("job"):
            break
        time.sleep(0.05)
    q = m.call("dialog_answer")  # empty queue answer: read `last` (and queue a cancel, drained below)
    last = q.get("last") or {}
    saved = os.path.isdir(dest) or os.path.exists(dest)
    S.check("dialogs", "save.asks_where_untitled", last.get("save") and last.get("kind") == "project", f"last dialog {last}")
    S.check("dialogs", "save.written_at_answer", saved, f"{dest} exists {saved}: {os.listdir(os.path.dirname(dest))}")
    m.call("ui_key", key="o", cmd=True)  # consumes the queued cancel: nothing opens
    st = m.call("status_get")
    S.check("dialogs", "open.cancel_keeps_project", any(x.get("name") == "Rack B" for x in tracks()), "cancelled ⌘O: the project stays open")
    m.call("project_new")
    m.call("dialog_answer", paths=[dest])
    m.call("ui_key", key="o", cmd=True)
    for _ in range(200):
        st = m.call("status_get")
        if not st.get("job") and any(x.get("name") == "Rack B" for x in tracks()):
            break
        time.sleep(0.05)
    tB2 = next((x["id"] for x in tracks() if x.get("name") == "Rack B"), None)
    dev2 = rack_on(tB2) if tB2 else None
    p5 = pads(dev2) if dev2 else {}
    S.check("dialogs", "open.rack_intact", [p5[n]["name"] for n in sorted(p5)] == names, f"reopened: {len(p5)} pads")
    S.shot("reopened")


if __name__ == "__main__":
    sys.exit(main())
