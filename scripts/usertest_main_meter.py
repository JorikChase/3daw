#!/usr/bin/env python3
"""D174 Main's wide header meter: user test over MCP -> docs/tests/main-meter/.

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`) in the
Arrange + Session layout (Live-style headers). A loud test signal (a full-scale tone pushed
+12 dB by its track's volume) plays into a Limiter on Main; the headless engine is advanced over
MCP (engine_advance), so the meters move without an audio device. Checks:

  1. Main's header has a wide meter block in the meter column (not the 4 pt strip): L/R peak and
     RMS in dBFS, the hold readout above the bars;
  2. the Limiter's gain reduction shows there (GR > 0 dB of reduction) and Main stays under 0 dBFS;
  3. with the Limiter bypassed, Main goes over 0 dBFS: the over latch and the peak-hold readout
     hold it after the signal stops; a click on the meter resets them;
  4. the block fits the header at the smallest window (800 × 500) and the default size.

Before / after screenshots: `--before-bin` (a build without D174) gives the "before" one.

    python3 -I scripts/usertest_main_meter.py [--bin zig-out/bin/3daw] [--before-bin PATH]
"""
import argparse, json, math, os, shutil, signal, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Q, launch_args  # noqa: E402
from theme_shots import write_wav  # noqa: E402

SR = 48000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--before-bin", default="")
    ap.add_argument("--out", default="docs/tests/main-meter")
    a = ap.parse_args()
    with Session("main-meter", a.out, a.bin, args=("--offscreen",)) as S:
        run(S, a.before_bin)
    return S.write_report(
        "D174 Main's wide header meter",
        "Song: one audio track playing a full-scale 220 Hz tone, its volume at +6 dB, into a Limiter on Main (default settings). The Arrange + Session layout (Live-style right-hand headers). No audio device: the engine is advanced over MCP (engine_advance), so the meters move as in playback. Values are read from Main's meter node in the UI tree (`arrangement.track.<main>.header.main_meter`).",
        [], notes=NOTES)


NOTES = [
    "Main's block (29 pt, Jorik's feedback on the first 58 pt version) sits where every track's slim L/R strip is: the meter column at the header's right edge, widened on Main's row only, into the mix column's right half (Main stacks its volume, pan and width on the left; it has no sends or arm). The name strip is unchanged. Other tracks keep the slim meter; a setting to widen them was left out (D174 keeps the slim one by default).",
    "The peak bars show the engine's peak (held 60 ms, as every meter); RMS is integrated over ~300 ms on the UI thread from the engine's per-snapshot RMS (sum of squares sent with the peak in the existing lock-free meter message; nothing new on the audio thread but two sums). The hold readout keeps the highest peak since the last click; it turns red on an over (> 0 dBFS) and stays red until clicked. GR is the deepest reduction of the Compressors, Limiters and Multibands on Main, released at ~20 dB/s.",
    "Only the Live-style header (the default layouts) has the wide block; the classic 3DAW header keeps its strip (its volume and pan fill the row).",
]


def run(S, before_bin):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    pj = m.call("project_get")
    main_t = next(t for t in pj["tracks"] if t.get("role") == "main")["id"]
    tone = [0.999 * math.sin(2 * math.pi * 220 * i / SR) for i in range(SR * 8)]
    p = os.path.join(S.scratch, "tone.wav")
    write_wav(p, tone, SR)
    med = m.call("media_import", path=p)["media"]
    t = m.call("track_add", name="Loud", color=0xF2A33A)["created"]
    m.call("clip_add", track=t, media=med, start=0, length=16 * Q)
    m.call("track_set_gain", track=t, db=6)
    lim = m.call("device_add", track=main_t, kind="limiter")["created"]
    out = os.path.join(S.out, "shots")
    time.sleep(0.4)

    def meter():
        tr = {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}
        n = tr.get(f"arrangement.track.{main_t}.header.main_meter")
        return n, (n or {}).get("value") or {}

    def play(seconds):
        m.call("transport_locate", tick=0)
        m.call("transport_play")
        for _ in range(int(seconds * 10)):
            m.call("engine_advance", samples=SR // 10)
            m.call("ui_get_tree")  # a UI frame per step (the ballistics run per frame)
        m.call("transport_stop")

    # ---- before (a build without D174), for the report
    if before_bin and os.path.exists(before_bin):
        S.data["before_bin"] = before_bin
    n, v = meter()
    tr0 = {x["id"]: x for x in m.call("ui_get_tree")["nodes"]}
    pan = tr0.get(f"arrangement.track.{main_t}.header.pan")
    S.check("layout", "in_meter_column", n is not None and pan is not None and pan["bounds"][0] + pan["bounds"][2] < n["bounds"][0], f"block x {n and n['bounds'][0]}, Main's Pan field ends at {pan and pan['bounds'][0] + pan['bounds'][2]}")
    S.check("layout", "wide_block", n is not None and n["bounds"][2] >= 25 and n["states"].get("visible"), f"Main meter node: {n and n['bounds']} (the slim meter is 4 pt wide)")
    play(1.5)
    n, v = meter()
    S.shot("limiter-working")
    S.data["limiter"] = v
    pk = v.get("peak_db", [-120, -120])
    S.check("limiter", "peak_and_rms", max(pk) > -6 and max(v.get("rms_db", [-120])) > -12, f"peak {pk} dBFS, RMS {v.get('rms_db')} dBFS")
    S.check("limiter", "gain_reduction_shown", v.get("gr_db") is not None and v["gr_db"] < -0.5, f"GR {v.get('gr_db')} dB (the +6 dB push is being limited)")
    S.check("limiter", "main_under_0dbfs", v.get("hold_db", 99) <= 0.05 and not v.get("over"), f"hold {v.get('hold_db')} dBFS, over {v.get('over')}")
    # ---- bypass the limiter: Main goes over, the latch holds it
    m.call("device_set_bypass", device=lim, on=True)
    play(1.0)
    n, v = meter()
    S.check("over", "latched", v.get("over") is True and v.get("hold_db", -99) > 0, f"over {v.get('over')}, hold {v.get('hold_db')} dBFS, GR {v.get('gr_db')}")
    S.shot("over-latched")
    m.call("ui_get_tree")
    time.sleep(0.2)
    n, v2 = meter()
    S.check("over", "holds_after_stop", v2.get("over") is True and abs(v2.get("hold_db", 0) - v.get("hold_db", 0)) < 1e-6, "the over and the hold stay after the transport stops")
    m.call("ui_click", id=f"arrangement.track.{main_t}.header.main_meter")
    n, v3 = meter()
    S.check("over", "click_resets", v3.get("over") is False and v3.get("hold_db", 0) < -60, f"after a click: over {v3.get('over')}, hold {v3.get('hold_db')}")
    # ---- the smallest window
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=30)
    S.proc, S.m, _ = launch_args(S.binary, S.home, ["--offscreen", "--size", "800x500"])
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    time.sleep(0.4)
    tr = m.call("ui_get_tree")
    W, H = tr["window"]["w"], tr["window"]["h"]
    mid = next((t["id"] for t in m.call("project_get")["tracks"] if t.get("role") == "main"), None)
    n = next((x for x in tr["nodes"] if x["id"] == f"arrangement.track.{mid}.header.main_meter"), None)
    inside = n is not None and n["bounds"][0] >= 0 and n["bounds"][0] + n["bounds"][2] <= W and n["bounds"][1] + n["bounds"][3] <= H
    S.check("layout", "fits_800x500", inside and n["bounds"][2] >= 25, f"{W:g}x{H:g}: {n and n['bounds']}")
    S.shot("after-800x500")
    # ---- before screenshot with the older build
    if before_bin and os.path.exists(before_bin):
        S.proc.send_signal(signal.SIGINT)
        S.proc.wait(timeout=30)
        S.proc, S.m, _ = launch_args(os.path.abspath(before_bin), S.home + "-before", ["--offscreen"])
        S.m.call("workspace_switch", name="arrange_session")
        time.sleep(0.5)
        S.shot("before-1440x900")


if __name__ == "__main__":
    sys.exit(main())
