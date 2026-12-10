#!/usr/bin/env python3
"""Recording and Settings ▸ Audio / Record / MIDI (R25 / D112): user test and A/B over MCP
-> docs/tests/recording/.

Launches its own 3DAW (scratch HOME, --no-audio --no-plugin-scan, TDAW_FAKE_INPUT=1: a 220 Hz
test signal at about −12 dBFS replaces the device input, so no microphone is needed; the engine
runs headless with engine_advance) and records the way Jorik would:

  1. the gear ▸ Audio ▸ Audio panel: driver, devices, latencies, input meters moving;
  2. Settings ▸ Record and MIDI inputs: count-in, exclusive arm, the ports list; settings.zon;
  3. arm a track with its header button, F9 / record, Space: the take grows on the track as a
     live waveform while recording, the finished clip replaces it, the file holds the input;
  4. Settings ▸ Audio ▸ Driver error compensation ▸ +10 ms, record again.

A/B: the same take recorded with compensation 0 (A, what an uncompensated recorder does) and
+10 ms (B): B must land exactly 480 samples (10 ms at 48 kHz) earlier, A exactly where the
record started; and the live take on screen (B, now) against nothing until stop (A, before
308bb4b; Live draws the take while recording too).

    python3 -I scripts/usertest_recording.py [--bin zig-out/bin/3daw]
"""
import argparse, math, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, Q, read_png, column_ink  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402
from usertest_render import read_wav, peak_db  # noqa: E402

SR = 48000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/recording")
    a = ap.parse_args()
    findings = []
    with Session("recording", a.out, a.bin, env={"TDAW_FAKE_INPUT": "1"}) as S:
        run(S, findings)
    return S.write_report("Recording and Settings ▸ Audio / Record / MIDI",
                          "Headless engine (`--no-audio`, advanced with `engine_advance`) with `TDAW_FAKE_INPUT=1`: a 220 Hz tone with a 4 Hz tremolo, peak about −12 dBFS, on inputs 1–2. There is no device, so the driver's own input and output latencies are 0 and only the driver error compensation moves takes; with an interface the reported round trip is added on top (R25 measured 33.7 + 20.0 ms on this Mac). Settings are changed through the gear menu with clicks, as a user would.",
                          findings)


def run(S, findings):
    m = S.m

    def tree():
        return S.tree()

    def item(path):
        """Click through the open menu by item names (prefix match), level by level."""
        ids = []
        for nm in path:
            t = tree()
            i = next((i for i, n in t.items() if i.startswith("ctx_menu.item.") and n.get("name", "").startswith(nm)
                      and (not ids or i.startswith(ids[-1] + "."))), None)
            if i is None:
                return ids, False
            m.call("ui_click", id=i)
            ids.append(i)
        return ids, True

    def settings(path, tm=None):
        m.call("ui_click", id="transport.settings")
        if tm:
            tm.step("click the gear")
        ids, ok = item(path)
        if tm:
            for nm in path:
                tm.step(f"click {nm}")
        return ok

    def escape():
        for _ in range(3):
            if not tree().get("ctx_menu"):
                return
            m.call("ui_key", key="escape")

    def adv(seconds, chunk=0.25):
        for _ in range(int(round(seconds / chunk))):
            m.call("engine_advance", samples=int(SR * chunk))
        time.sleep(0.05)

    # ---------------------------------------------------------------- 1. Audio panel
    m.call("workspace_switch", name="arrange_session")
    ok = settings(["Audio", "Audio panel"])
    adv(0.25)
    time.sleep(0.2)
    t = tree()
    S.check("panel", "panel.opens_from_gear", ok and "dialog.audio" in t, "gear ▸ Audio ▸ Audio panel: meters, latency")
    rows = {k.split(".")[-1]: t[k].get("value") for k in t if k.startswith("dialog.audio.") and t[k].get("value") is not None}
    S.data["audio_panel"] = rows
    S.check("panel", "panel.rows", all(k in rows for k in ("driver", "input", "output", "rate", "buffer", "in_latency", "out_latency", "overall", "mic")), {k: rows.get(k) for k in ("input", "rate", "buffer", "overall", "mic")})
    S.check("panel", "panel.fake_input_named", "Fake" in str(rows.get("input")), rows.get("input"))
    meters = [float(t[k]["value"]) for k in sorted(t) if k.startswith("dialog.audio.meter.")]
    S.check("panel", "panel.input_meters_move", len(meters) >= 2 and meters[0] > -20 and meters[1] > -26, f"input meters {meters} dBFS (input 1 ≈ −12, input 2 ≈ −18)")
    st = m.call("status_get")["audio"]
    okp = S.check("panel", "status.input_peaks", st["input_peak_db"] and st["input_peak_db"][0] > -20, f"status_get.audio.input_peak_db {st['input_peak_db']} (the panel showed {meters})")
    if not okp:
        findings.append("**MCP `status_get` input peaks and track meters drain the same registers as the UI (bigger):** `Engine.snapshot` swaps the input peaks and merges the meter messages, and both the UI frame and `status_get` take a snapshot. With a device, `status_get` sees only what arrived since the last frame (a few ms) and steals that peak from the on-screen meter; headless it reads −150 dB right after the UI has shown −16 dB. Needs a peak-hold (or a per-reader max) instead of swap-to-zero. Fixed here only for `engine_advance`, which took a snapshot just to report the playhead and so ate every peak it had produced (the panel meters read −160 dB headless before this branch).")
    S.shot("audio-panel")
    if "dialog.audio.close" in t:
        m.call("ui_click", id="dialog.audio.close")

    # ---------------------------------------------------------------- 2. Record and MIDI menus
    m.call("ui_click", id="transport.settings")
    item(["Record"])
    t = tree()
    rec = sorted(n.get("name", "") for i, n in t.items() if i.startswith("ctx_menu.item.") and i.count(".") == 3)
    S.check("menus", "record.items", all(any(r.startswith(x) for r in rec) for x in ("Count-in", "Record quantisation", "Default warp mode", "Exclusive arm", "Exclusive solo")), rec)
    S.shot("settings-record")
    escape()
    m.call("ui_click", id="transport.settings")
    item(["MIDI inputs"])
    t = tree()
    midi = sorted(n.get("name", "") for i, n in t.items() if i.startswith("ctx_menu.item.") and i.count(".") == 3)
    S.check("menus", "midi.ports_listed", len(midi) >= 1, f"MIDI inputs: {midi}")
    escape()
    settings(["Record", "Count-in", "1 bar"])
    escape()
    zon = None
    for root, _, files in os.walk(S.home):
        if "settings.zon" in files:
            zon = os.path.join(root, "settings.zon")
    txt = open(zon).read() if zon else ""
    S.check("menus", "settings.zon_saved", zon is not None and "count_in" in txt, f"{zon and zon.replace(S.home, '$HOME')}: count_in in file {('count_in' in txt)}")
    settings(["Record", "Count-in", "None"])
    escape()

    # ---------------------------------------------------------------- 3. record a take
    ref_wav = os.path.join(S.scratch, "ref.wav")
    write_wav(ref_wav, synth("pad", seconds=8.0, bpm=120))
    ref_media = m.call("media_import", path=ref_wav)["media"]
    tref = m.call("track_add", name="Ref")["created"]
    cref = m.call("clip_add", track=tref, media=ref_media, start=0, length=16 * Q, name="ref")["created"]
    m.call("track_set_mute", track=tref, on=True)
    tv = m.call("track_add", name="Vox")["created"]
    time.sleep(0.3)
    t = tree()
    m.call("ui_click", id=f"arrangement.track.{tv}.header.arm")
    armed = next(x for x in m.call("project_get")["tracks"] if x["id"] == tv)["arm"]
    S.check("take", "arm.header_button", armed, f"Vox armed {armed}")

    def lane_x(beat):
        b = tree()[next(i for i in tree() if i.endswith(f".clip.{cref}"))]["bounds"]
        return b[0] + beat * b[2] / 16.0

    def lane_ink(b0, b1):
        p = os.path.join(S.scratch, "lane.png")
        time.sleep(0.2)
        m.shot(p)
        png = read_png(p)
        tb = tree()[f"arrangement.track.{tv}"]["bounds"]
        x0, x1 = lane_x(b0), lane_x(b1)
        col = column_ink(png, (x0, tb[1] + 2, max(1, x1 - x0), tb[3] - 4), png[0] / 1440.0, thr=60)
        return sum(1 for c in col if c > 4) / max(len(col), 1)

    def take(at_beat, seconds, label):
        tm = Timer(label)
        m.call("transport_locate", tick=at_beat * Q)
        S.flush()
        m.call("transport_record", on=True)
        tm.step("record on (F9)")
        m.call("ui_key", key="space")
        tm.step("Space")
        adv(seconds / 2)
        mid = m.call("status_get")
        ink1 = lane_ink(at_beat, at_beat + seconds * 2)
        S.shot(f"{label}-recording-half")
        adv(seconds / 2)
        ink2 = lane_ink(at_beat, at_beat + seconds * 2)
        m.call("ui_key", key="space")
        tm.step("Space (stop)")
        m.call("transport_record", on=False)
        tm.stop()
        S.flush(512)
        for _ in range(60):
            clips = next(x for x in m.call("project_get")["tracks"] if x["id"] == tv)["clips"]
            if any(c["start"] >= (at_beat - 1) * Q and c["start"] <= at_beat * Q for c in clips):
                break
            S.flush(512)
            time.sleep(0.05)
        c = max(clips, key=lambda c: c["id"]) if clips else None
        return tm, mid, ink1, ink2, c

    tA, mid, ink1, ink2, cA = take(4, 2.0, "take-A-comp0")
    S.check("take", "rec.status_while_recording", mid.get("recording") and mid.get("playing"), f"recording {mid.get('recording')}, playing {mid.get('playing')}, playhead {mid['playhead'] / Q:.2f} beats")
    S.check("take", "live.waveform_grows", ink1 > 0.15 and ink2 > ink1 * 1.4, f"share of lane columns with ink over beats 4–8: half-way {ink1:.2f}, at the end {ink2:.2f}")
    S.check("take", "take.clip_created", cA is not None, f"clip {cA and cA.get('name')}")
    S.shot("take-A-done")
    pj = m.call("project_get")
    med = {x["id"]: x for x in pj["media"]}
    if cA:
        mA = med[cA["media"]]
        path = os.path.join(S.project_folder or "", mA["path"]) if not os.path.isabs(mA["path"]) else mA["path"]
        info, ch = read_wav(path)
        x = ch[0]
        zc = sum(1 for i in range(1, len(x)) if x[i - 1] < 0 <= x[i])
        hz = zc / (len(x) / SR)
        S.check("take", "take.file_holds_input", abs(peak_db(x) + 12) < 1.5 and abs(hz - 220) < 3, f"{info['frames']} frames ({info['frames'] / SR:.2f} s), peak {peak_db(x):.1f} dBFS, {hz:.1f} Hz")
        S.check("take", "take.length", abs(info["frames"] - 2 * SR) <= 512, f"{info['frames']} frames for a 2.00 s take")
        S.check("take", "compA.lands_at_record_start", cA["start"] == 4 * Q, f"start {cA['start']} ticks = {cA['start'] / Q:.4f} beats (record started at 4)")
        S.data["take_A"] = {"start": cA["start"], "frames": info["frames"], "peak_db": peak_db(x), "hz": hz}
        os.makedirs(os.path.join(S.out, "audio"), exist_ok=True)
        import shutil
        shutil.copy(path, os.path.join(S.out, "audio", "take-A (fake input, 2 s, 24-bit).wav"))

    # ---------------------------------------------------------------- 4. +10 ms driver error compensation
    tc = Timer("gear ▸ Audio ▸ Driver error compensation ▸ +10 ms")
    ok = settings(["Audio", "Driver error compensation", "+10 ms"], tc)
    tc.stop()
    escape()
    settings(["Audio", "Audio panel"])
    t = tree()
    S.check("latency", "comp.menu_sets_10ms", ok and "10.0 ms" in str(t.get("dialog.audio.overall", {}).get("value")), f"Overall latency: {t.get('dialog.audio.overall', {}).get('value')}")
    S.shot("audio-panel-comp-10ms")
    if "dialog.audio.close" in t:
        m.call("ui_click", id="dialog.audio.close")
    S.check("latency", "status.overall_ms", m.call("status_get")["audio"]["overall_ms"] == 10, f"status_get.audio.overall_ms {m.call('status_get')['audio']['overall_ms']}")
    tB, _, _, _, cB = take(12, 2.0, "take-B-comp10")
    want = 12 * Q - round(480 * Q * 2 / SR)  # 480 samples at 120 BPM (2 beats/s)
    okB = cB is not None and cB["start"] == want
    S.check("latency", "compB.lands_10ms_early", okB, f"start {cB and cB['start']} ticks, want {want} (12 beats − 480 samples = {(12 * Q - want)} ticks)")
    S.shot("take-B-done")
    dt = (12 * Q - cB["start"]) / (Q * 2) * SR if cB else None
    S.ab("Latency compensation (same 2 s take, record started on the beat)",
         {"label": "A: compensation 0 (no compensation)", "steps": tA.steps, "seconds": tA.seconds, "correct": cA is not None and cA["start"] == 4 * Q},
         {"label": "B: +10 ms driver error compensation", "steps": tB.steps, "seconds": tB.seconds, "correct": okB},
         "B. Its take is moved exactly 480 samples (10 ms) earlier, to where it was played against the song; A stays where the audio arrived, late by the whole round trip. Setting it is 4 clicks from the gear (Live: Preferences ▸ Audio, a number field). With an interface the reported input + output latency is added automatically, as in Live.",
         {"shift measured": f"{dt:.1f} samples" if dt is not None else "n/a", "set via menu": f"{len(tc.steps)} clicks, {tc.seconds:.2f} s"})
    S.ab("Seeing the take while recording",
         {"label": "A: before R25 round 2 (and the headless default): nothing on the track until stop", "steps": ["record", "wait", "stop"], "seconds": None, "correct": "the take appears only at stop"},
         {"label": "B: the live take: a growing clip with its waveform", "steps": ["record", "wait", "stop"], "seconds": None, "correct": ink2 > ink1 > 0.15},
         "B. Same steps, but the take is visible while it records (half-way {:.0%} of the 4 beats inked, at the end {:.0%}), as in Live, so a dead input shows at once instead of after the take.".format(ink1, ink2),
         {"lane ink half-way / end": f"{ink1:.2f} / {ink2:.2f}"})
    settings(["Audio", "Driver error compensation", "0 ms"])
    escape()


if __name__ == "__main__":
    sys.exit(main())
