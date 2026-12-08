#!/usr/bin/env python3
"""Tune screenshots over MCP (D82, docs/tune.md): Classic look and the Alien Studio workspace.

Drives a running 3DAW (`HOME=<scratch> zig-out/bin/3daw --no-audio --no-plugin-scan --port 7494`),
imports a synthesised sung phrase (detuned notes, scoops, vibrato), puts Tune on it, opens Tune's
full editor area, analyses the clip into notes, drags one note to a new target, and saves
`ui_screenshot` PNGs into OUT (default docs/tune/shots/):

    python3 -I scripts/tune_shots.py --port 7494

Standard library only; reuses the helpers of scripts/theme_shots.py.
"""
import argparse, math, os, random, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp, write_wav, Q  # noqa: E402


def sung(sr=48000):
    """A phrase in A minor (A3 C4 B3 A3 G3 E3 F3 A3), each note a little off, with scoops, glides
    and vibrato on the long notes; a vowel-ish source-filter voice plus a little breath noise."""
    notes = [(57, 0.55, -25, 0), (60, 0.35, 18, 0), (59, 0.35, -12, 0), (57, 0.9, 8, 45),
             (55, 0.45, -30, 0), (52, 0.4, 20, 0), (53, 0.6, -15, 30), (57, 1.2, 5, 60)]
    rnd = random.Random(3)
    out = [0.0] * int(0.25 * sr)
    ph = 0.0
    formants = [(730, 70, 1.0), (1090, 90, 0.5), (2440, 130, 0.25)]
    for i, (m, dur, det, vib) in enumerate(notes):
        n = int(dur * sr)
        prev = notes[i - 1][0] if i else m
        for j in range(n):
            t = j / sr
            c = det + (prev - m) * 100 * math.exp(-t / 0.04) + vib * min(1, max(0, (t - 0.25) / 0.3)) * math.sin(2 * math.pi * 5.6 * t)
            f0 = 440 * 2 ** ((m + c / 100 - 69) / 12)
            ph += 2 * math.pi * f0 / sr
            y = 0.0
            k = 1
            while k * f0 < 6000 and k < 40:
                fk = k * f0
                env = sum(g * bw * F / math.sqrt((F * F - fk * fk) ** 2 + (bw * fk) ** 2) for F, bw, g in formants)
                y += env / (1 + fk / 300) * math.sin(k * ph)
                k += 1
            a = min(1, t / 0.02, (dur - t) / 0.03)
            out.append(0.12 * y * a + 0.002 * rnd.gauss(0, 1))
    out += [0.0] * int(0.3 * sr)
    pk = max(abs(v) for v in out)
    return [0.5 * v / pk for v in out]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=7494)
    ap.add_argument("--out", default="docs/tune/shots")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    m = Mcp(a.port)
    m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "tune-shots", "version": "0"}})

    def shot(name):
        time.sleep(0.5)
        m.shot(os.path.join(a.out, name))

    tmp = tempfile.mkdtemp(prefix="3daw-tune-")
    p = os.path.join(tmp, "vox.wav")
    write_wav(p, sung())
    media = m.call("media_import", path=p)["media"]
    tid = m.call("track_add", name="Vox", color=0xFF4FD8)["created"]
    clip = m.call("clip_add", track=tid, media=media, start=0, length=12 * Q, name="lead vocal")["created"]
    tune = m.call("device_add", track=tid, kind="tune")["created"]
    m.call("fx_set_param", device=tune, param=0, value=9)  # key A
    m.call("fx_set_param", device=tune, param=1, value=2)  # minor
    m.call("ui_click", id=f"arrangement.track.{tid}.header")
    m.call("ui_click", id=f"device_panel.tab.{tune}")
    res = m.call("tune_analyse", device=tune)
    print("analyse:", res)
    learned = m.call("tune_learn", device=tune)
    print("learn:", learned.get("learned"))
    cur = m.call("tune_curve", device=tune, clip=clip, max_points=50)
    notes = cur["notes"]
    if len(notes) > 3:
        n = notes[3]  # the long vibrato A3: pull it up to C4 at 80 %
        m.call("tune_note_set", note=n["id"], start=n["start"], end=n["end"], target=60, amount=0.8)
    # a tool area for Tune next to the arrangement (Classic look, the default)
    areas = m.call("area_list")
    main_id = next((x["id"] for x in areas.get("areas", []) if x.get("editor") in ("arrangement", "arrange")), "main")
    m.call("area_split", area=main_id, dir="horizontal", frac=0.62, editor="tool")
    m.call("ui_theme_set", id="classic")
    shot("01-tune-classic-graph.png")
    # Alien Studio (its voice area is a Tune tool area)
    m.call("workspace_switch", name="Alien Studio")
    time.sleep(0.5)
    m.call("ui_click", id=f"device_panel.tab.{tune}")
    shot("02-tune-alien-studio.png")
    m.call("workspace_switch", name="3DAW Default")


if __name__ == "__main__":
    main()
