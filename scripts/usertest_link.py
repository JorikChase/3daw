#!/usr/bin/env python3
"""D139 user test: Ableton Link between two headless 3DAWs on this machine.

Two 3DAWs (`--headless --no-audio --no-plugin-scan`, scratch HOMEs, nothing on screen) join one
Link session over loopback and are driven over MCP (`transport_link`, `project_set_tempo`,
`transport_play` / `transport_stop`). Without an audio device each runs its engine on the Link
clock (link_ctl.zig's headless clock), so phase is measured on real transports.

Checks: both see each other (peer count), tempo both ways, Play waits for the session's bar and
both transports share the beat phase, Start Stop Sync both ways, Link off drops the peer, the
switch is saved in settings.zon. Never touches Ableton Live or the user's own 3DAW windows.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_link.py
Writes docs/tests/link/{report.md, results.json}.
"""
import os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, launch_args, REPO  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "link")
HEADLESS = ("--headless",)


def wait(pred, timeout=15.0, step=0.1):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = pred()
        if v:
            return v, time.time() - t0
        time.sleep(step)
    return pred(), time.time() - t0


def phase(beat, q):
    return beat % q


def phase_err(a, b, q):
    d = (a - b) % q
    return d - q if d >= q / 2 else d


def transport_phase_gap(A, B):
    """Beat-phase difference of the two transports at one moment (beats), from each one's last
    audio block: its transport beat and that block's session time."""
    a, b = A["link"](), B["link"]()
    bpm = a["session_tempo"]
    # carry A's transport beat to B's block time (same machine, same Link clock)
    a_at_b = a["last_local_beat"] + (b["last_beat_at_us"] - a["last_beat_at_us"]) / 1e6 * bpm / 60
    return phase_err(a_at_b, b["last_local_beat"], a["quantum"]), a, b


def main():
    os.makedirs(OUT, exist_ok=True)
    with Session("link", OUT, args=HEADLESS) as S:
        home_b = os.path.join(S.scratch, "home-b")
        pb, mb, _ = launch_args(S.binary, home_b, HEADLESS)
        try:
            A = {"m": S.m, "link": lambda **k: S.call("transport_link", **k)}
            B = {"m": mb, "link": lambda **k: mb.call("transport_link", **k)}
            run(S, A, B, home_b)
        finally:
            try:
                pb.send_signal(2)
                pb.wait(timeout=20)
            except Exception:
                pb.kill()
    return S.write_report(
        "Ableton Link (D139)",
        "Two headless 3DAWs on this Mac (loopback, no audio device: the engine runs on the Link clock) "
        "join one Link session through Ableton's Link SDK and are driven over MCP.",
        S.data.get("findings", []),
        notes=["macOS firewall: off on this Mac (no incoming-connection prompt seen). With it on, an "
               "unsigned build may ask once; the test needs only loopback.",
               "Ableton Live was not used: peers are 3DAW instances only."])


def run(S, A, B, home_b):
    findings = []
    S.data["findings"] = findings
    # 1. available, off, alone
    a0, b0 = A["link"](), B["link"]()
    S.check("start", "link.available", a0["available"] and b0["available"], f"A {a0['available']}, B {b0['available']}")
    S.check("start", "link.off_by_default", not a0["on"] and not b0["on"], f"A on={a0['on']}, B on={b0['on']}")

    # 2. both on: each sees the other
    S.call("project_set_tempo", bpm=120)
    B["m"].call("project_set_tempo", bpm=90)
    A["link"](on=True)
    B["link"](on=True)
    (ok, secs) = wait(lambda: A["link"]()["peers"] == 1 and B["link"]()["peers"] == 1, 20)
    a, b = A["link"](), B["link"]()
    S.check("join", "peers.both_see_one", ok, f"A peers {a['peers']}, B peers {b['peers']} after {secs:.1f} s")
    S.data["join_seconds"] = round(secs, 2)
    (ok, _) = wait(lambda: abs(A["link"]()["tempo"] - B["link"]()["tempo"]) < 0.01, 10)
    a, b = A["link"](), B["link"]()
    S.check("join", "tempo.one_session_tempo", ok, f"A {a['tempo']:.2f} BPM, B {b['tempo']:.2f} BPM (A joined first: its 120 is the session's)")

    # 3. tempo both ways
    S.call("project_set_tempo", bpm=133)
    (ok, secs) = wait(lambda: abs(B["link"]()["tempo"] - 133) < 1e-9, 10)
    b = B["link"]()
    S.check("tempo", "a_to_b.133", ok, f"B's project tempo {b['tempo']!r} after {secs:.2f} s (exactly 133, not Link's µs-rounded 133.00006)")
    B["m"].call("project_set_tempo", bpm=97.5)
    (ok, secs) = wait(lambda: abs(A["link"]()["tempo"] - 97.5) < 1e-9, 10)
    a = A["link"]()
    S.check("tempo", "b_to_a.97_5", ok, f"A's project tempo {a['tempo']!r} after {secs:.2f} s")
    proj = S.call("project_get")
    S.check("tempo", "a.project_has_it", abs(proj.get("tempo_bpm", 0) - 97.5) < 1e-9, f"project_get tempo_bpm {proj.get('tempo_bpm')}")

    # 4. Play: A starts (with a peer: on the session's next bar), then B, in phase
    A["m"].call("transport_play")
    (ok, secs) = wait(lambda: A["link"]()["playing"], 8)
    S.check("phase", "a.starts", ok, f"A playing after {secs:.2f} s (≤ one bar at 97.5 BPM = 2.46 s)")
    time.sleep(0.7)
    B["m"].call("transport_play")
    w = B["link"]()
    S.data["b_waiting_right_after_play"] = w["waiting"] or w["playing"]
    (ok, secs) = wait(lambda: B["link"]()["playing"], 8)
    S.check("phase", "b.starts_on_the_bar", ok, f"B playing after {secs:.2f} s (waited for the session's bar)")
    time.sleep(1.5)
    gaps = []
    for _ in range(10):
        g, a, b = transport_phase_gap(A, B)
        gaps.append(g)
        time.sleep(0.1)
    worst_ms = max(abs(g) for g in gaps) * 60 / a["session_tempo"] * 1000
    S.data["phase_gaps_beats"] = gaps
    S.check("phase", "transports.same_phase", worst_ms < 1.0, f"worst gap between A's and B's transport phase over 10 reads: {worst_ms:.3f} ms (quantum {a['quantum']})")
    S.check("phase", "each.on_session_phase", abs(a["phase_err_us"]) < 1000 and abs(b["phase_err_us"]) < 1000, f"A {a['phase_err_us']} µs, B {b['phase_err_us']} µs off the session")
    # a locate on B: it is put back on phase
    c0 = B["link"]()["corrections"]
    B["m"].call("transport_locate", tick=int(705600 * 8.37))
    time.sleep(0.6)
    g, a, b = transport_phase_gap(A, B)
    S.check("phase", "locate.back_on_phase", b["corrections"] > c0 and abs(g) * 60 / a["session_tempo"] * 1000 < 1.0, f"B corrections {c0} → {b['corrections']}, gap {abs(g) * 60 / a['session_tempo'] * 1000:.3f} ms")
    A["m"].call("transport_stop")
    B["m"].call("transport_stop")
    time.sleep(0.3)

    # 5. Start Stop Sync both ways
    A["link"](start_stop=True)
    B["link"](start_stop=True)
    A["m"].call("transport_play")
    (ok, secs) = wait(lambda: B["link"]()["playing"], 8)
    S.check("start_stop", "a_play_starts_b", ok, f"B started by A's Play after {secs:.2f} s")
    time.sleep(0.8)
    g, a, b = transport_phase_gap(A, B)
    S.check("start_stop", "in_phase", abs(g) * 60 / a["session_tempo"] * 1000 < 1.0, f"gap {abs(g) * 60 / a['session_tempo'] * 1000:.3f} ms")
    B["m"].call("transport_stop")
    (ok, secs) = wait(lambda: not A["link"]()["playing"], 8)
    S.check("start_stop", "b_stop_stops_a", ok, f"A stopped by B's Stop after {secs:.2f} s")
    A["link"](start_stop=False)
    B["link"](start_stop=False)
    A["m"].call("transport_play")
    time.sleep(1.5)
    b = B["link"]()
    S.check("start_stop", "off.b_stays", not b["playing"], f"Start Stop Sync off: B playing={b['playing']} while A plays")
    A["m"].call("transport_stop")

    # 6. B leaves: A is alone again
    B["link"](on=False)
    (ok, secs) = wait(lambda: A["link"]()["peers"] == 0, 15)
    S.check("leave", "a.alone", ok, f"A peers {A['link']()['peers']} {secs:.1f} s after B turned Link off")
    B["m"].call("project_set_tempo", bpm=150)
    time.sleep(1.0)
    a = A["link"]()
    S.check("leave", "tempo.local_again", abs(a["tempo"] - 97.5) < 1e-9, f"B at 150 BPM with Link off; A stays at {a['tempo']}")

    # 7. the switch is saved
    zon = os.path.join(S.home, "Library", "Application Support", "3DAW", "settings.zon")
    txt = open(zon).read() if os.path.exists(zon) else ""
    S.check("prefs", "settings.zon.link", ".link = true" in txt, f"{zon.replace(S.scratch, '<scratch>')}: {'.link = true' if '.link = true' in txt else 'no .link = true'}")
    if worst_ms >= 0.05:
        findings.append(f"Transport phase gap up to {worst_ms:.3f} ms between the two instances (threshold 1 ms).")


if __name__ == "__main__":
    sys.exit(main())
