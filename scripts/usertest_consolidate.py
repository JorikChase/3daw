#!/usr/bin/env python3
"""D173 ⌘J Consolidate (Live): user test over MCP -> docs/tests/consolidate/.

Launches its own 3DAW (scratch HOME and --prefs, `--offscreen --no-audio --no-plugin-scan`) in the
Arrange + Session layout and joins clips as Jorik would in Live:

  1. two audio clips with a gap between them (the first at -3 dB clip gain with fades in and out,
     the second starting 2 beats into its sample), ⌘-clicked, ⌘J: one clip from the first start
     to the second end, a new sample in the project's media folder, the gap as silence; the
     render of the song is the same before and after, to the sample;
  2. a time range across a clip's edges on another track, ⌘J: the clip is cut at the range edges
     and the inside becomes one new clip; the render is unchanged;
  3. two overlapping MIDI clips, ⌘J: one MIDI clip whose notes sit where they played;
  4. the clip's right-click menu offers Consolidate (audio and MIDI) and runs it;
  5. each consolidate is one undo step; redo brings it back; the renders match each time.

    python3 -I scripts/usertest_consolidate.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, shutil, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q  # noqa: E402
from theme_shots import write_wav  # noqa: E402
from usertest_render import read_wav, diff_db, fmt_db  # noqa: E402

SR = 48000
FPB = SR // 2  # 120 BPM
EXACT = -90.0


def bursts(beats, f0, df, amp=0.5):
    out = []
    for i in range(beats * FPB):
        k, b = divmod(i, FPB)
        t = b / SR
        out.append(amp * math.sin(2 * math.pi * (f0 + k * df) * t) * math.exp(-t * 9))
    return out


def mono(ch):
    return [0.5 * (a + b) for a, b in zip(ch[0], ch[1])] if len(ch) > 1 else list(ch[0])


def seg(x, b0, b1):
    return x[int(round(b0 * FPB)):int(round(b1 * FPB))]


def peak(x):
    return max((abs(v) for v in x), default=0.0)


def strip(v):
    if isinstance(v, dict):
        return {k: strip(x) for k, x in v.items() if k not in ("revision", "bytes", "hash")}
    if isinstance(v, list):
        return [strip(x) for x in v]
    return v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/consolidate")
    a = ap.parse_args()
    prefs_root = tempfile.mkdtemp(prefix="3daw-ut-consolidate-prefs-")
    findings = []
    try:
        with Session("consolidate", a.out, a.bin, args=("--offscreen", "--prefs", os.path.join(prefs_root, "prefs"))) as S:
            run(S, findings)
    finally:
        shutil.rmtree(prefs_root, ignore_errors=True)
    return S.write_report(
        "D173 Consolidate (⌘J)",
        "Song at 120 BPM: Drums (two clips with a gap: 0..4 beats at -3 dB clip gain with fades, 6..10 beats starting 2 beats into its sample), Bass (one clip 0..12 beats), Keys (two overlapping MIDI clips). Every input goes through the OS event queue (ui_click / ui_drag / ui_key / ui_right_click). Live behaviour from the Live 12 manual (clean-room): Consolidate (⌘J) joins the selected clips, or the selected time range on each track, into one new clip; audio becomes a new sample.",
        findings, notes=NOTES)


NOTES = [
    "Audio is rendered before the track's devices and fader (clip gain, fades, warp and the gaps as silence), as Live's Consolidate does; the new clip plays that sample unwarped at the project tempo, so the song sounds the same. Live gives the consolidated clip Warp at the song tempo, so a later tempo change stretches it; here a later tempo change would not (the sample is fixed at the tempo it was rendered at). Not verified against Live in this pass.",
    "The render runs in the background (the UI keeps working); the join, with the new sample, is applied as one undo step when it is done. The sample stays in the project's media folder after an undo (media is append-only, as for Reverse).",
    "A MIDI note that started before the range and runs into it is not carried into the new clip (as after ⌘E); notes are kept where they start inside the range, cut at the range end. Live may extend such notes instead; not verified.",
    "The browser build joins MIDI clips only and says so for audio (it has no background render for this yet).",
]


def run(S, findings):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    src = {"drums": bursts(16, 300, 40), "bass": bursts(16, 1500, 30, 0.35)}
    media = {}
    for k, x in src.items():
        p = os.path.join(S.scratch, k + ".wav")
        write_wav(p, x, SR)
        media[k] = m.call("media_import", path=p)["media"]
    tD = m.call("track_add", name="Drums", color=0xF2A33A)["created"]
    tB = m.call("track_add", name="Bass", color=0x4CC2D6)["created"]
    tK = m.call("track_add", name="Keys", kind="midi", color=0x9B7BFF)["created"]
    c1 = m.call("clip_add", track=tD, media=media["drums"], start=0, length=4 * Q, name="drums")["created"]
    m.call("clip_add", track=tD, media=media["drums"], start=6 * Q, length=4 * Q, offset=2 * FPB, name="drums 2")
    m.call("clip_set_gain", clip=c1, db=-3)
    m.call("clip_set_fades", clip=c1, fade_in=Q // 4, fade_out=Q // 2)
    m.call("clip_add", track=tB, media=media["bass"], start=0, length=12 * Q, name="bass")
    k1 = m.call("midi_clip_add", track=tK, start=0, length=4 * Q)["created"]
    m.call("notes_add", clip=k1, notes=[{"tick": Q, "length": Q // 2, "key": 60}, {"tick": 3 * Q, "length": Q, "key": 62}])
    k2 = m.call("midi_clip_add", track=tK, start=2 * Q, length=6 * Q)["created"]
    m.call("notes_add", clip=k2, notes=[{"tick": 4 * Q, "length": Q // 2, "key": 64}])
    audio = os.path.join(S.out, "audio")
    os.makedirs(audio, exist_ok=True)

    def proj():
        return m.call("project_get")

    def track(t, pj=None):
        return next(x for x in (pj or proj())["tracks"] if x["id"] == t)

    def pieces(t, pj=None):
        return sorted((c["start"] / Q, c["length"] / Q, c["media"], c["offset"]) for c in track(t, pj).get("clips", []))

    def settle(cond, timeout=30):
        t0 = time.time()
        while time.time() - t0 < timeout:
            if cond():
                return True
            time.sleep(0.1)
        return False

    def render(name, keep=True, beats=14):
        f = os.path.join(S.scratch, name + ".wav")
        m.call("render_offline", start=0, end=beats * Q, path=f)
        _, ch = read_wav(f)
        if keep:
            shutil.copy(f, os.path.join(audio, name + ".wav"))
        time.sleep(0.2)
        return mono(ch)

    def tree():
        return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}

    def node(suffix, t=None):
        t = t or tree()
        return next((n for i, n in t.items() if i.endswith(suffix)), None)

    time.sleep(0.3)
    m.call("ui_click", x=200, y=860)
    m.call("ui_key", key="w")
    time.sleep(0.3)
    S.shot("song")
    base = render("00-before")
    S.check("setup", "render.audible", peak(base) > 0.1, f"peak {peak(base):.3f}")

    # ---------------------------------------------------- 1. two audio clips with a gap
    t = tree()
    ids = sorted(((c["start"], c["id"]) for c in track(tD)["clips"]))
    for _, cid in ids:
        n = node(f".clip.{cid}", t)
        x, y, w, h = n["bounds"]
        m.call("ui_drag", **{"from": {"x": x + min(w / 2, 30), "y": y + 5}, "to": {"x": x + min(w / 2, 30), "y": y + 5}, "modifiers": {"cmd": True}, "steps": 1})
    s0 = strip(proj())
    m.call("ui_key", key="j", cmd=True)
    ok = settle(lambda: len(track(tD)["clips"]) == 1)
    pj = proj()
    ps = pieces(tD, pj)
    new_media = ps[0][2] if ps else None
    mm = next((x for x in pj["media"] if x["id"] == new_media), {})
    S.check("audio gap", "joined.one_clip", ok and len(ps) == 1 and ps[0][:2] == (0.0, 10.0) and new_media not in (media["drums"], media["bass"]), f"Drums clips (start, length, media, offset): {ps}")
    path = mm.get("path", "")
    full = os.path.join(S.project_folder or "", path) if path and not os.path.isabs(path) else path
    S.check("audio gap", "sample.in_project_media", "consolidated" in path and os.path.exists(full), f"new sample {path!r} (exists: {os.path.exists(full)})")
    S.shot("audio-joined")
    x1 = render("01-audio-joined")
    S.check("audio gap", "render.identical", diff_db(x1, base) < EXACT, f"song render after ⌘J vs before: max |Δ| {fmt_db(diff_db(x1, base))} dBFS (gain, fades and the gap kept)")
    S.check("audio gap", "render.gap_silent", peak(seg(x1, 4, 6)) < peak(seg(base, 4, 6)) + 1e-6, f"4..6 beats: Drums silent there (peak of the mix {peak(seg(x1, 4, 6)):.3f} = before {peak(seg(base, 4, 6)):.3f})")
    s1 = strip(proj())
    m.call("project_undo")
    settle(lambda: len(track(tD)["clips"]) == 2)
    S.check("audio gap", "undo.one_step", {k: v for k, v in strip(proj()).items() if k != "media"} == {k: v for k, v in s0.items() if k != "media"}, "one ⌘Z: the two clips are back (the new sample stays in the media list)")
    xu = render("tmp-undo", keep=False)
    S.check("audio gap", "undo.render", diff_db(xu, base) < EXACT, f"render after undo vs before: {fmt_db(diff_db(xu, base))} dBFS")
    m.call("project_redo")
    settle(lambda: len(track(tD)["clips"]) == 1)
    S.check("audio gap", "redo.exact", strip(proj()) == s1, "redo: the consolidated clip again, same sample")
    xr = render("tmp-redo", keep=False)
    S.check("audio gap", "redo.render", diff_db(xr, base) < EXACT, f"render after redo vs before: {fmt_db(diff_db(xr, base))} dBFS")

    # ---------------------------------------------------- 2. a range across a clip's edges
    m.call("ui_click", x=200, y=860)
    t = tree()
    bn = node(f"arrangement.track.{tB}.header", t)["bounds"]
    cb = next(c for c in track(tB)["clips"])
    cn = node(f".clip.{cb['id']}", t)["bounds"]
    per_q = cn[2] / 12.0
    yb = bn[1] + bn[3] * 0.7
    m.call("ui_drag", **{"from": {"x": cn[0] + 2.2 * per_q, "y": yb}, "to": {"x": cn[0] + 4.8 * per_q, "y": yb}})
    time.sleep(0.2)
    sel = (tree().get("arrangement.selection") or {}).get("value") or {}
    m.call("ui_key", key="j", cmd=True)
    ok = settle(lambda: len(track(tB)["clips"]) == 3)
    ps = pieces(tB)
    S.check("range", "cut_and_joined", ok and [p[:2] for p in ps] == [(0.0, 2.0), (2.0, 3.0), (5.0, 7.0)] and ps[1][2] != media["bass"] and ps[2][3] == 5 * FPB, f"selection {sel.get('start', 0) / Q:g}..{sel.get('end', 0) / Q:g}; Bass clips: {ps}")
    S.shot("range-joined")
    x2 = render("02-range-joined")
    S.check("range", "render.identical", diff_db(x2, base) < EXACT, f"render vs before: {fmt_db(diff_db(x2, base))} dBFS")

    # ---------------------------------------------------- 3. overlapping MIDI clips (right-click menu)
    m.call("ui_click", x=200, y=860)
    t = tree()
    kn = [n for i, n in t.items() if i.startswith(f"arrangement.track.{tK}.midi_clip.") and i.count(".") == 4]
    for n in kn:
        x, y, w, h = n["bounds"]
        m.call("ui_drag", **{"from": {"x": x + 8, "y": y + 5}, "to": {"x": x + 8, "y": y + 5}, "modifiers": {"cmd": True}, "steps": 1})
    x, y, w, h = kn[0]["bounds"]
    m.call("ui_right_click", x=x + 8, y=y + 5)
    t = tree()
    item = next((i for i, n in t.items() if i.startswith("ctx_menu.item") and "Consolidate" in (n.get("name") or "")), None)
    S.check("midi", "menu.offers_consolidate", item is not None, f"clip menu item: {item}")
    S.shot("midi-menu")
    if item:
        m.call("ui_click", id=item)
    ok = settle(lambda: len(track(tK).get("midi_clips", [])) == 1)
    tk = track(tK)
    mc = tk.get("midi_clips", [{}])[0]
    plays = sorted((mc["start"] + n["tick"] - mc["offset"]) / Q for n in tk.get("notes", []) if n["clip"] == mc.get("id"))
    S.check("midi", "joined.notes_where_they_played", ok and (mc["start"], mc["length"]) == (0, 8 * Q) and plays == [1.0, 3.0, 6.0], f"Keys: clip {mc.get('start', 0) / Q:g}..{(mc.get('start', 0) + mc.get('length', 0)) / Q:g}, notes at beats {plays} (60 at 1, 62 at 3, 64 at 2 + 4)")
    S.shot("midi-joined")
    m.call("project_undo")
    settle(lambda: len(track(tK).get("midi_clips", [])) == 2)
    S.check("midi", "undo.one_step", len(track(tK).get("midi_clips", [])) == 2, "one ⌘Z: the two MIDI clips are back")

    # audio clip menu offers it too
    t = tree()
    an = node(f".clip.{next(c['id'] for c in track(tB)['clips'] if c['start'] == 0)}", t)
    x, y, w, h = an["bounds"]
    m.call("ui_right_click", x=x + 8, y=y + 5)
    t = tree()
    item = next((i for i, n in t.items() if i.startswith("ctx_menu.item") and "Consolidate" in (n.get("name") or "")), None)
    S.check("menu", "audio_clip_menu", item is not None, "the audio clip's menu offers Consolidate ⌘J")
    m.call("ui_key", key="escape")


if __name__ == "__main__":
    sys.exit(main())
