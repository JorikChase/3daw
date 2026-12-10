#!/usr/bin/env python3
"""D94 genre pattern library: user test and A/B over MCP -> docs/tests/pattern-library/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, TDAW_DIALOGS=stub: the
Import…/Export dialogs are answered through MCP `dialog_answer`, nothing opens on screen) and
does what Jorik would do with a drum kit and no beat yet:

  1. a MIDI track with a Sampler Rack loaded from a kit folder (17 synthesised hits named by
     sound, on C1 upward: not on General MIDI keys, so the role → pad mapping has to work);
  2. the Patterns + Playlist workspace: the step sequencer's list is closed; the Patterns chip
     opens it; ‹ › steps through every genre;
  3. a click auditions a pattern on the track (looping), a second click stops it;
  4. a double-click with no clip makes a clip on the selected MIDI track with the pattern, every
     role on the pad that names it; one ⌘Z takes it away again;
  5. a drag onto an empty spot of the track's lane makes a second clip there;
  6. Export writes the clip as a .zon pattern file, Import… reads it back into the list as
     "My patterns";
  7. two patterns of every genre rendered through the kit at the genre's tempo
     (audio/<genre>-<pattern>.wav, mono 16-bit 22.05 kHz).

A/B: (A) the same House beat programmed by hand in the step sequencer (a new clip, one click per
hit, rows scrolled when needed) against (B) the library (open the list, double-click). Steps,
time, and whether the notes match the pattern (positions; velocities).

    python3 -I scripts/usertest_pattern_library.py [--bin zig-out/bin/3daw]
"""
import argparse, array, json, math, os, random, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q  # noqa: E402
from usertest_render import read_wav, peak_db  # noqa: E402
import usertest_lib as UL  # noqa: E402

_all_reports = UL.crash_reports


def _our_reports():
    """Other sessions run their own 3DAW (and plug-in hosts) on this Mac: count only reports of
    our process or a child of it (once its pid is known)."""
    found = _all_reports()
    pid = getattr(UL, "_ut_pid", None)
    if pid is None:
        return found
    out = set()
    for f in found:
        try:
            head = open(f, errors="replace").read(6000)
        except OSError:
            continue
        if f'"pid" : {pid},' in head or f'"parentPid" : {pid},' in head:
            out.add(f)
    return out


UL.crash_reports = _our_reports

SR = 48000
STEP = Q // 4
# file stem -> synth (pads get the stem as name; the names carry the role)
KIT = ["01 kick", "02 snare", "03 clap", "04 rim", "05 closed hat", "06 open hat", "07 pedal hat", "08 low tom",
       "09 mid tom", "10 high tom", "11 ride", "12 ride bell", "13 crash", "14 shaker", "15 cowbell", "16 conga", "17 perc wood"]


# ---------------------------------------------------------------- a small synthesised kit (clean-room)

def synth(name, rng):
    def env(i, n, k):
        return math.exp(-k * i / n)

    def noise():
        return rng.uniform(-1, 1)

    def hp(xs, a=0.85):  # one-pole high-pass: brighter noise for hats / cymbals
        out, py, px = [], 0.0, 0.0
        for x in xs:
            py = a * (py + x - px)
            px = x
            out.append(py)
        return out

    nm = name.split(" ", 1)[1]
    if nm == "kick":
        n = int(0.35 * SR)
        ph, xs = 0.0, []
        for i in range(n):
            f = 45 + 110 * math.exp(-i / (0.03 * SR))
            ph += 2 * math.pi * f / SR
            xs.append(math.sin(ph) * env(i, n, 5))
        return xs
    if nm in ("snare", "clap", "rim"):
        d = {"snare": 0.22, "clap": 0.25, "rim": 0.05}[nm]
        n = int(d * SR)
        xs = []
        for i in range(n):
            t = i / SR
            if nm == "snare":
                x = 0.55 * noise() * env(i, n, 6) + 0.5 * math.sin(2 * math.pi * 185 * t) * env(i, n, 12)
            elif nm == "clap":
                burst = sum(math.exp(-(t - o) * 180) for o in (0, 0.011, 0.023) if t >= o)
                x = noise() * (0.6 * burst + 0.4 * math.exp(-t * 14)) * 0.8
            else:
                x = math.sin(2 * math.pi * 1700 * t) * env(i, n, 9) + 0.3 * noise() * env(i, n, 20)
            xs.append(x)
        return hp(xs, 0.97) if nm != "rim" else xs
    if "hat" in nm or nm in ("ride", "crash", "shaker", "ride bell"):
        d = {"closed hat": 0.06, "open hat": 0.35, "pedal hat": 0.08, "ride": 0.9, "crash": 1.4, "shaker": 0.09, "ride bell": 0.7}[nm]
        n = int(d * SR)
        xs = [noise() * env(i, n, 4 if nm in ("ride", "crash") else 6) for i in range(n)]
        if nm in ("ride", "ride bell"):
            for i in range(n):
                t = i / SR
                xs[i] = 0.35 * xs[i] + sum(0.2 * math.sin(2 * math.pi * f * t) for f in ((3200, 4620, 5310) if nm == "ride" else (2350, 3510))) * env(i, n, 3)
        return hp(xs, 0.7 if nm != "shaker" else 0.8)
    if "tom" in nm or nm == "conga":
        f0 = {"low tom": 95, "mid tom": 135, "high tom": 180, "conga": 260}[nm]
        n = int(0.35 * SR)
        ph, xs = 0.0, []
        for i in range(n):
            ph += 2 * math.pi * f0 * (1 + 0.4 * math.exp(-i / (0.02 * SR))) / SR
            xs.append(math.sin(ph) * env(i, n, 6))
        return xs
    if nm == "cowbell":
        n = int(0.3 * SR)
        return [0.5 * (math.copysign(1, math.sin(2 * math.pi * 545 * i / SR)) + math.copysign(1, math.sin(2 * math.pi * 815 * i / SR))) * 0.5 * env(i, n, 7) for i in range(n)]
    n = int(0.06 * SR)  # perc wood: a short block
    return [math.sin(2 * math.pi * 1050 * i / SR) * env(i, n, 10) for i in range(n)]


def write_wav(path, xs, rate=SR):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, x)) * 22000)) for x in xs))


def small_copy(src, dst):
    """32-bit float render -> mono 16-bit 22.05 kHz (keeps the report folder small)."""
    info, ch = read_wav(src)
    mono = [sum(c[i] for c in ch) / len(ch) for i in range(info["frames"])]
    step = info["rate"] / 22050
    out = [mono[int(i * step)] for i in range(int(len(mono) / step))]
    with wave.open(dst, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(array.array("h", (int(max(-1, min(1, x)) * 32767) for x in out)).tobytes())
    return info, peak_db(mono)


# ---------------------------------------------------------------- pattern text (what the user expects)

def steps_of(s):
    return [c for c in s if c not in "| "]


def expect_hits(pattern_src, role_keys):
    """{(step, key)} of a 16th-grid pattern's drum lanes (the A/B reference)."""
    out = {}
    for role, steps in pattern_src:
        for i, c in enumerate(steps_of(steps)):
            if c in "xXog?":
                out[(i, role_keys[role])] = c
    return out


HOUSE = [("kick", "X...|x...|x...|x..."), ("clap", "....|x...|....|x..."), ("open_hat", "..x.|..x.|..x.|..x."), ("hat", ".g.g|.g.g|.g.g|.g.g")]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/pattern-library")
    a = ap.parse_args()
    findings = []
    with Session("pattern-library", a.out, a.bin) as S:
        run(S, findings)
    return S.write_report("Pattern library (D94)",
                          "A kit folder of 17 synthesised hits named by sound (`01 kick.wav` … `17 perc wood.wav`) loaded into a Sampler Rack on C1 upward, so no pad sits on its General MIDI key and every hit has to find its pad by name. The library is the shipped one (13 genre files in `design/patterns/`). File dialogs run on the MCP stub (`TDAW_DIALOGS=stub`): each Import…/Export is answered with `dialog_answer` before the click.",
                          findings,
                          notes=["A/B times are MCP-driven (no human reaction or aiming time): they rank the paths, the step counts carry the real cost. At about one second per aimed click, the by-hand beat is ~20 s plus 9 velocity edits; the library ~2 s.",
                                 "Audition timing is frame-driven (the UI sends note on/off as each frame passes the hit's time): good for hearing a groove, up to one frame (8–17 ms) late per hit. Applying writes exact ticks.",
                                 "Renders: the pattern applied to a 2-bar clip (repeated; a pattern longer than the clip grows it) at the middle of the pattern's suggested tempo range, then rendered offline and reduced to mono 16-bit 22.05 kHz."])


def J(v):
    return json.loads(v) if isinstance(v, str) else (v or {})


def R(n):
    b = n["bounds"]
    return dict(zip("xywh", b)) if isinstance(b, list) else b


def tree_value(t, nid):
    v = t.get(nid, {}).get("value")
    return json.loads(v) if isinstance(v, str) else (v or {})


def run(S, findings):
    m = S.m
    UL._ut_pid = S.proc.pid
    S.crashes0 = set()  # from here on only our process's reports count
    kit = os.path.join(S.scratch, "kit")
    os.makedirs(kit)
    rng = random.Random(94)
    for nm in KIT:
        write_wav(os.path.join(kit, nm + ".wav"), synth(nm, rng))

    def click_top(nid):
        """Click a node near its top-left: the floating step sequencer covers the middle of the
        arrangement's first rows (a user clicks what they can see)."""
        n = S.tree().get(nid)
        if not n:
            return False
        b = R(n)
        m.call("ui_click", x=b["x"] + min(30, b["w"] / 2), y=b["y"] + 5)
        time.sleep(0.15)
        return True

    def track(tid):
        return next(t for t in m.call("project_get")["tracks"] if t["id"] == tid)

    def clip_notes(cid):
        p = m.call("project_get")
        for t in p["tracks"]:
            for c in t.get("midi_clips", []):
                if c["id"] == cid:
                    ns = c.get("notes")
                    if ns is None:
                        ns = [n for n in t.get("notes", []) if n.get("clip") in (cid, c.get("content", cid))]
                    return ns
        return []

    # ---- setup: a MIDI track with a Sampler Rack from the kit
    tid = m.call("track_add", name="Drums", kind="midi")["created"]
    r = m.call("rack_load", track=tid, paths=[kit])
    dev = r["device"]
    pads = {p["note"]: p for p in m.call("rack_state", device=dev)["pads"]}
    S.check("setup", "rack.loaded", len(r["loaded"]) == len(KIT), f"{len(r['loaded'])} pads from the kit folder, notes {min(pads)}–{max(pads)}")
    names = {n: p.get("name", "") for n, p in pads.items()}
    S.data["pads"] = names
    for _ in range(60):  # the window opens a moment after the MCP server
        try:
            m.call("workspace_switch", name="patterns_playlist")
            break
        except RuntimeError:
            time.sleep(0.5)
    time.sleep(0.4)
    click_top(f"arrangement.track.{tid}.header")
    time.sleep(0.3)
    t = S.tree()
    S.check("list", "closed.by_default", "patlib" not in t and "step_seq.act.patterns" in t, "the step sequencer shows the Patterns chip; no list until it is pressed")
    S.shot("workspace-list-closed")

    # ---- open the list, browse every genre
    m.call("ui_click", id="step_seq.act.patterns")
    time.sleep(0.3)
    t = S.tree()
    lv = tree_value(t, "patlib")
    genres = lv.get("genres", [])
    S.check("list", "opens", "patlib" in t and len(genres) == 13, f"{len(genres)} genres, {lv.get('patterns')} patterns; first: {lv.get('genre')}")
    S.shot("list-open-house")
    seen = {}
    for k in range(len(genres)):
        t = S.tree()
        g = tree_value(t, "patlib").get("genre")
        items = [n for i, n in t.items() if i.startswith("patlib.item.")]
        seen[g] = [J(n.get("value"))["name"] for n in items]
        if k in (3, 12):
            S.shot(f"list-genre-{g.lower().replace(' ', '-').replace('&', 'and')}")
        m.call("ui_click", id="patlib.genre_next")
        time.sleep(0.15)
    t = S.tree()
    S.check("list", "genres.cycle", len(seen) == 13 and tree_value(t, "patlib").get("genre") == genres[0], f"stepped through {len(seen)} genres and back to {genres[0]}; rows visible in the (floating) step sequencer per genre: " + ", ".join(f"{g} {len(v)}" for g, v in seen.items()))
    S.data["genres"] = seen
    # rows are buttons of ≥ 24 pt
    small = [i for i, n in t.items() if i.startswith(("patlib.item.", "patlib.play.", "patlib.genre", "patlib.import", "patlib.export")) and min(R(n)["w"], R(n)["h"]) < 23.5]
    S.check("list", "targets.24pt", not small, f"too small: {small}" if small else "every row, play button and control ≥ 24 pt")

    items = sorted((i for i in t if i.startswith("patlib.item.")), key=lambda s: int(s.rsplit(".", 1)[1]))
    first = items[0]
    first_v = J(t[first]["value"])

    # ---- audition: click = play (looping), again = stop
    m.call("ui_click", id=first)
    time.sleep(1.2)
    v1 = tree_value(S.tree(), "patlib")
    S.shot("audition-playing")
    time.sleep(1.2)
    v2 = tree_value(S.tree(), "patlib")
    m.call("ui_click", id=f"patlib.play.{first_v['index']}")
    time.sleep(0.2)
    v3 = tree_value(S.tree(), "patlib")
    S.check("audition", "plays.loops.stops", v1.get("auditioning") == first_v["index"] and v2.get("audition_notes", 0) > v1.get("audition_notes", 0) > 0 and v3.get("auditioning") is None,
            f"playing {v1.get('auditioning')}; notes sent after 1.2 s {v1.get('audition_notes')}, after 2.4 s {v2.get('audition_notes')} (bar = 2 s at 120 BPM: the second pass); stopped → {v3.get('auditioning')}")
    S.check("audition", "no.edit", not track(tid).get("midi_clips"), "auditioning changes nothing in the project")

    # ---- B of the A/B: the library (no clip yet: double-click makes one)
    tb = Timer("Library: open the list, double-click the pattern")
    tb.step("Patterns chip (list already open: counted)")
    m.call("ui_double_click", id=first)
    tb.step(f"double-click “{first_v['name']}”")
    for _ in range(40):
        time.sleep(0.05)
        mcs = track(tid).get("midi_clips", [])
        if mcs and clip_notes(mcs[0]["id"]):
            break
    tb.stop()
    mcs = track(tid).get("midi_clips", [])
    cB = mcs[0]["id"] if mcs else None
    notesB = clip_notes(cB) if cB else []
    S.shot("applied-double-click")
    keys = {}
    for n, nm in names.items():
        for role, frag in (("kick", "kick"), ("clap", "clap"), ("open_hat", "open hat"), ("hat", "closed hat")):
            if frag in nm:
                keys[role] = n
    want = expect_hits(HOUSE, keys)
    gotB = {(round(n["tick"] / STEP) % 16, n["key"]) for n in notesB}
    ok_pos = set(want) == gotB
    vel = {"X": 127, "x": 100, "o": 72, "g": 40}
    vel_ok = all(any(round(n["tick"] / STEP) % 16 == s and n["key"] == k and abs(n["velocity"] * 127 - vel[c]) < 2 for n in notesB) for (s, k), c in want.items())
    S.check("apply", "double_click.new_clip", cB is not None and len(mcs) == 1 and mcs[0].get("name") == first_v["name"], f"clip “{mcs[0].get('name') if mcs else None}” at {mcs[0]['start'] // Q if mcs else '?'} q, {len(notesB)} notes")
    S.check("apply", "roles.to.pads", ok_pos and vel_ok, f"kick→{names.get(keys.get('kick'))} ({keys.get('kick')}), clap→{names.get(keys.get('clap'))}, open hat→{names.get(keys.get('open_hat'))}, hat→{names.get(keys.get('hat'))}; positions {'match' if ok_pos else 'differ'}, velocities {'match (accent 127, hit 100, ghost 40)' if vel_ok else 'differ'}")
    msg = tree_value(S.tree(), "patlib").get("message", "")
    S.check("apply", "message.names.pads", "kick" in msg, f"list footer: “{msg}”")
    S.data["ab_B_notes"] = len(notesB)

    # one undo step
    m.call("project_undo")
    time.sleep(0.2)
    S.check("apply", "one.undo.step", not track(tid).get("midi_clips"), "⌘Z once: the new clip and its notes are gone together" if not track(tid).get("midi_clips") else f"after one undo: clips {[c['name'] for c in track(tid).get('midi_clips', [])]}, notes {len(clip_notes(track(tid)['midi_clips'][0]['id']))}")
    if track(tid).get("midi_clips"):
        m.call("project_undo")
        time.sleep(0.2)
        findings.append("A double-click with no clip is two undo steps (the new clip, then its notes): the clip has to exist before its notes can go in. Applying onto an existing clip is one step.")
    m.call("project_redo")
    time.sleep(0.2)
    if not track(tid).get("midi_clips") or not clip_notes(track(tid)["midi_clips"][0]["id"]):
        m.call("project_redo")
        time.sleep(0.2)

    # ---- A of the A/B: the same beat by hand in the step sequencer
    click_top(f"arrangement.track.{tid}.header")
    ta = Timer("By hand: a new clip, one click per hit in the step sequencer")
    t = S.tree()
    lanes = [f"arrangement.track.{tid}"]
    lane = lanes[0] if lanes else None
    # a clip at bar 9 (empty spot): double-click the lane there
    r = R(t[lane]) if lane else None
    clips_before = {c["id"] for c in track(tid).get("midi_clips", [])}
    hand_clip = None
    if r:
        # the arrangement maps ticks to x; bar 9 lies right of the first clip
        cl0 = track(tid)["midi_clips"][0]
        cn = t.get(f"arrangement.track.{tid}.midi_clip.{cl0['id']}")
        if cn:
            px_per_tick = R(cn)["w"] / cl0["length"]
            x = R(cn)["x"] + (8 * 4 * Q - cl0["start"]) * px_per_tick + 4
        else:
            x = r["x"] + r["w"] * 0.6
        m.call("ui_double_click", x=x, y=r["y"] + r["h"] / 2)
        ta.step("double-click the lane: a new MIDI clip")
        time.sleep(0.3)
        new = [c for c in track(tid).get("midi_clips", []) if c["id"] not in clips_before]
        hand_clip = new[0]["id"] if new else None
    if hand_clip is None:
        hand_clip = m.call("midi_clip_add", track=tid, start=8 * 4 * Q, length=4 * Q)["created"]
        ta.step("new MIDI clip")
        findings.append("By-hand path: double-clicking the playlist lane did not add a clip through MCP here; the A/B used `midi_clip_add` for that one step.")
    click_top(f"arrangement.track.{tid}.midi_clip.{hand_clip}") if f"arrangement.track.{tid}.midi_clip.{hand_clip}" in S.tree() else None
    ta.step("select it (step sequencer shows it)")
    time.sleep(0.2)
    t = S.tree()
    sv = tree_value(t, "step_seq")
    clicks, missing = 0, []
    for (s, k), c in sorted(want.items()):
        cid = f"step_seq.cell.{k}.{s}"
        if cid not in S.tree():
            # rows / pages out of view: the user scrolls to it (each press counted)
            for nav in ("rows_up", "rows_down", "page_prev", "page_next"):
                for _ in range(16):
                    tt = S.tree()
                    if cid in tt or f"step_seq.act.{nav}" not in tt:
                        break
                    m.call("ui_click", id=f"step_seq.act.{nav}")
                    ta.step(nav)
                    time.sleep(0.05)
                if cid in S.tree():
                    break
            if cid not in S.tree():
                missing.append(cid)
                continue
        m.call("ui_click", id=cid)
        clicks += 1
        ta.step(f"cell {names.get(k, k)} step {s + 1}")
    ta.stop()
    notesA = clip_notes(hand_clip)
    st = track(tid)["midi_clips"]
    hc = next(c for c in st if c["id"] == hand_clip)
    gotA = {(round((n["tick"] - hc.get("offset", 0)) / STEP) % 16, n["key"]) for n in notesA}
    S.shot("by-hand-step-sequencer")
    A_ok = gotA == set(want)
    velA = sorted({round(n["velocity"] * 127) for n in notesA})
    S.check("ab", "by_hand.same.positions", A_ok, f"{len(notesA)} notes by hand ({clicks} cell clicks, step_seq {sv}); missing cells {missing}")
    S.ab("House “Four on the floor” on the Sampler Rack: by hand vs library",
         ta.as_dict(f"positions {'match' if A_ok else 'differ'}; velocities all {velA} (accents and ghosts need a velocity edit each)"),
         tb.as_dict(f"positions {'match' if ok_pos else 'differ'}; velocities {'match the pattern' if vel_ok else 'differ'}"),
         f"The library took {len(tb.steps)} steps in {tb.seconds:.2f} s against {len(ta.steps)} steps in {ta.seconds:.2f} s by hand ({len(ta.steps) / max(1, len(tb.steps)):.0f}× fewer steps), and only the library gets the accents and ghost notes without further edits.",
         {"hits in the pattern": len(want), "ghost/accent hits that need a velocity edit by hand": sum(1 for c in want.values() if c in "Xg"), "speed-up (time)": f"{ta.seconds / max(tb.seconds, 1e-3):.1f}×"})

    # ---- drag onto an empty spot of the lane: a new clip there
    t = S.tree()
    items = sorted((i for i in t if i.startswith("patlib.item.")), key=lambda s: int(s.rsplit(".", 1)[1]))
    second = items[1] if len(items) > 1 else items[0]
    sec_v = J(t[second]["value"])
    lane = f"arrangement.track.{tid}"
    before = {c["id"] for c in track(tid).get("midi_clips", [])}
    if lane:
        lr = R(t[lane])
        cl0 = track(tid)["midi_clips"][0]
        cn = t.get(f"arrangement.track.{tid}.midi_clip.{cl0['id']}")
        x = (R(cn)["x"] + (16 * 4 * Q - cl0["start"]) * R(cn)["w"] / cl0["length"] + 6) if cn else lr["x"] + lr["w"] * 0.85
        x = min(x, lr["x"] + lr["w"] - 10)
        m.call("ui_drag", **{"from": second, "to": {"x": x, "y": lr["y"] + lr["h"] / 2}})
        time.sleep(0.5)
    new = [c for c in track(tid).get("midi_clips", []) if c["id"] not in before]
    S.check("drag", "onto.lane.new_clip", len(new) == 1 and len(clip_notes(new[0]["id"])) > 0 and new[0].get("name") == sec_v["name"], f"new clip {[(c['name'], c['start'] // Q) for c in new]} with {len(clip_notes(new[0]['id'])) if new else 0} notes")
    S.shot("dragged-onto-lane")
    # drag onto the existing hand-made clip: replaces its notes
    t = S.tree()
    hn = t.get(f"arrangement.track.{tid}.midi_clip.{hand_clip}")
    if hn:
        hb = R(hn)
        m.call("ui_drag", **{"from": second, "to": {"x": hb["x"] + hb["w"] / 2, "y": hb["y"] + 5}})
        time.sleep(0.5)
        hn2 = clip_notes(hand_clip)
        S.check("drag", "onto.clip.replaces", len(hn2) == len(clip_notes(new[0]["id"])) if new else False, f"the by-hand clip now holds “{sec_v['name']}”: {len(hn2)} notes (was {len(notesA)})")

    # ---- export / import
    dest = os.path.join(S.scratch, "My groove.zon")
    click_top(f"arrangement.track.{tid}.midi_clip.{cB}") if cB and f"arrangement.track.{tid}.midi_clip.{cB}" in S.tree() else None
    cur = track(tid)["midi_clips"][0]["id"]
    click_top(f"arrangement.track.{tid}.midi_clip.{cur}") if f"arrangement.track.{tid}.midi_clip.{cur}" in S.tree() else None
    time.sleep(0.2)
    m.call("dialog_answer", paths=[dest])
    m.call("ui_click", id="patlib.export_")
    for _ in range(40):
        if os.path.exists(dest):
            break
        time.sleep(0.05)
    txt = open(dest).read() if os.path.exists(dest) else ""
    S.check("files", "export.writes_zon", '.format = "3daw-patterns"' in txt and ".lanes" in txt, f"{os.path.basename(dest)}: {len(txt)} bytes, {txt.count('.role')} lanes")
    if txt:
        open(os.path.join(S.out, "exported-example.zon"), "w").write(txt)
    m.call("dialog_answer", paths=[dest])
    m.call("ui_click", id="patlib.import")
    time.sleep(0.4)
    lv = tree_value(S.tree(), "patlib")
    S.check("files", "import.adds_genre", lv.get("genre") == "My patterns" and len(lv.get("genres", [])) == 14, f"list shows “{lv.get('genre')}” ({len(lv.get('genres', []))} genres): “{lv.get('message')}”")
    S.shot("imported-my-patterns")
    # a cancelled import changes nothing
    m.call("dialog_answer")
    m.call("ui_click", id="patlib.import")
    time.sleep(0.3)
    lv2 = tree_value(S.tree(), "patlib")
    S.check("files", "import.cancel", len(lv2.get("genres", [])) == 14, "cancelled: still 14 genres")
    # a file that is not a pattern file: refused with a message
    bad = os.path.join(S.scratch, "theme.zon")
    open(bad, "w").write('.{ .name = "not a pattern" }\n')
    m.call("dialog_answer", paths=[bad])
    m.call("ui_click", id="patlib.import")
    time.sleep(0.3)
    lv3 = tree_value(S.tree(), "patlib")
    S.check("files", "import.refuses_other_zon", len(lv3.get("genres", [])) == 14 and "not a pattern file" in lv3.get("message", ""), f"“{lv3.get('message')}”")

    # ---- renders: two patterns per genre through the kit
    os.makedirs(os.path.join(S.out, "audio"), exist_ok=True)
    rc = m.call("midi_clip_add", track=tid, start=0, length=8 * Q)["created"] if False else None
    # a dedicated 2-bar clip
    render_at = 10 * 4 * Q  # bar 11: on screen, right of the floating step sequencer
    rc = m.call("midi_clip_add", track=tid, start=render_at, length=8 * Q, name="Render")["created"]
    time.sleep(0.2)
    # mute everything else on the track: render only the range of this clip
    while tree_value(S.tree(), "patlib").get("genre") != genres[0]:
        m.call("ui_click", id="patlib.genre_next")
        time.sleep(0.1)
    rendered = []
    for gi, g in enumerate(genres):
        t = S.tree()
        items = sorted((i for i in t if i.startswith("patlib.item.")), key=lambda s: int(s.rsplit(".", 1)[1]))
        picks = []
        for i in items:
            v = J(t[i]["value"])
            if v["variation"] != "fill" and len(picks) < 2:
                picks.append((i, v))
        for nid, v in picks:
            if f"arrangement.track.{tid}.midi_clip.{rc}" in S.tree():
                click_top(f"arrangement.track.{tid}.midi_clip.{rc}")
            time.sleep(0.15)
            m.call("ui_double_click", id=nid)
            time.sleep(0.35)
            bpm = round((v["tempo"][0] + v["tempo"][1]) / 2)
            m.call("project_set_tempo", bpm=bpm)
            c = next(c for c in track(tid)["midi_clips"] if c["id"] == rc)
            ns = clip_notes(rc)
            fn = f"{g.lower().replace(' ', '-').replace('&', 'and').replace('/', '-')}--{v['name'].lower().replace(' ', '-').replace('/', '-')}.wav"
            tmp = os.path.join(S.scratch, fn)
            m.call("render_offline", start=render_at, end=render_at + c["length"], path=tmp)
            info, pk = small_copy(tmp, os.path.join(S.out, "audio", fn))
            rendered.append({"genre": g, "pattern": v["name"], "bpm": bpm, "meter": v["meter"], "notes": len(ns), "seconds": round(info["frames"] / info["rate"], 2), "peak_db": round(pk, 1), "file": fn})
        if gi == 6:
            S.shot("render-clip-afrobeats")
        m.call("ui_click", id="patlib.genre_next")
        time.sleep(0.15)
    m.call("project_set_tempo", bpm=120)
    S.data["renders"] = rendered
    silent = [r["file"] for r in rendered if r["peak_db"] < -40 or r["notes"] == 0]
    S.check("render", "every.genre.sounds", len({r["genre"] for r in rendered}) == 13 and not silent, f"{len(rendered)} renders over {len({r['genre'] for r in rendered})} genres; silent/empty: {silent}")
    findings.append("Rendered examples (pattern, tempo, notes, peak): " + "; ".join(f"{r['genre']} “{r['pattern']}” {r['bpm']} BPM {r['meter'][0]}/{r['meter'][1]}, {r['notes']} notes, {r['peak_db']} dBFS" for r in rendered))

    # ---- close: the list goes away, nothing else changed
    m.call("ui_click", id="step_seq.act.patterns")
    time.sleep(0.2)
    S.check("list", "closes", "patlib" not in S.tree(), "the Patterns chip closes the list")
    S.shot("closed-again")


if __name__ == "__main__":
    sys.exit(main())
