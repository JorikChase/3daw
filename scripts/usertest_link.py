#!/usr/bin/env python3
"""D139 / D145 / D146 user test: Ableton Link between two headless 3DAWs on this machine.

Two 3DAWs (`--headless --no-audio --no-plugin-scan`, scratch HOMEs, nothing on screen) join one
Link session over loopback and are driven over MCP (`transport_link`, `project_set_tempo`,
`transport_play` / `transport_stop`). Without an audio device each runs its engine on the Link
clock (link_ctl.zig's headless clock), so phase is measured on real transports.

Checks: both see each other (peer count), tempo both ways, Play waits for the session's bar and
both transports share the beat phase, Start Stop Sync both ways, Link off drops the peer, the
switch is saved in settings.zon. D146: a peer's tempo is no undo step (a local one is), and an undo
of something else keeps it. D145: a forced drift (`transport_link drift_ms`, a stall's worth) is
glided out by a playback-rate trim with no playhead jump; past 20 ms it jumps. Never touches Ableton Live or the user's own 3DAW windows.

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
        "Ableton Link (D139, D145, D146)",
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

    # 3b. D146: a peer's tempo is not an undo step; a local one is; an undo keeps the peer's
    def steps(m):
        return m.call("history_get")["undo_steps"]
    a0, b0 = steps(A["m"]), steps(B["m"])
    B["m"].call("project_set_tempo", bpm=140)
    (ok, _) = wait(lambda: abs(A["link"]()["tempo"] - 140) < 1e-9, 10)
    a1, b1 = steps(A["m"]), steps(B["m"])
    S.check("undo", "peer_tempo.no_step", ok and a1 == a0, f"A took B's 140 BPM: A's undo steps {a0} → {a1}")
    S.check("undo", "local_tempo.a_step", b1 == b0 + 1, f"B set 140 BPM itself: B's undo steps {b0} → {b1}")
    A["m"].call("track_add", name="D146 probe")
    a2 = steps(A["m"])
    B["m"].call("project_set_tempo", bpm=141)
    (ok, _) = wait(lambda: abs(A["link"]()["tempo"] - 141) < 1e-9, 10)
    a3 = steps(A["m"])
    A["m"].call("project_undo")
    time.sleep(0.4)
    a, b = A["link"](), B["link"]()
    names = [t.get("name") for t in S.call("project_get").get("tracks", [])]
    S.check("undo", "undo_keeps_peer_tempo", ok and a3 == a2 and "D146 probe" not in names and abs(a["tempo"] - 141) < 1e-9 and abs(b["tempo"] - 141) < 1e-9,
            f"A added a track ({a0} → {a2} steps), B set 141 (A: {a3} steps), A undid: the track is {'gone' if 'D146 probe' not in names else 'still there'}, A {a['tempo']} BPM, B {b['tempo']} BPM")
    S.data["d146_undo_steps"] = {"a": [a0, a1, a2, a3, steps(A["m"])], "b": [b0, b1]}
    B["m"].call("project_set_tempo", bpm=97.5)
    wait(lambda: abs(A["link"]()["tempo"] - 97.5) < 1e-9, 10)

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

    # 4b. D145: a 5 ms drift on B (a stall's worth) glides back onto the phase without a jump
    time.sleep(0.5)
    b = B["link"]()
    g0, j0 = b["glides"], b["jumps"]
    B["link"](drift_ms=5)
    trace = []
    t0 = time.time()
    while time.time() - t0 < 3.5:
        b = B["link"]()
        trace.append((round(time.time() - t0, 2), b["phase_err_us"], b["trim_ppm"]))
        time.sleep(0.1)
    g, a, b = transport_phase_gap(A, B)
    gap_ms = abs(g) * 60 / a["session_tempo"] * 1000
    errs = [abs(e) for _, e, _ in trace]
    first = next((i for i, e in enumerate(errs) if e > 1000), 0)
    mono = all(errs[i + 1] <= errs[i] + 21 for i in range(first, len(errs) - 1))
    settled = next((t for t, e, p in trace if abs(e) < 1000 and p == 0 and t > 0.2), None)
    trims = [p for _, _, p in trace]
    S.data["d145_trace_s_errus_ppm"] = trace
    S.check("drift", "glide.no_jump", b["glides"] == g0 + 1 and b["jumps"] == j0,
            f"B glides {g0} → {b['glides']}, jumps {j0} → {b['jumps']}")
    S.check("drift", "glide.smooth", mono and max(abs(p) for p in trims) == 2500,
            f"phase error {max(errs)} µs → {errs[-1]} µs, never growing; trim {max(trims, key=abs)} ppm at most (cap ±2500 = 0.25 %)")
    S.check("drift", "glide.back_on_phase", settled is not None and gap_ms < 1.0,
            f"back within 1 ms after {settled} s (5 ms at 0.25 % = 2 s); A–B transport gap now {gap_ms:.3f} ms")
    S.data["d145_glide_seconds"] = settled
    # past 20 ms: a jump
    B["link"](drift_ms=30)
    time.sleep(0.5)
    g, a, b = transport_phase_gap(A, B)
    gap_ms = abs(g) * 60 / a["session_tempo"] * 1000
    S.check("drift", "big_gap.jumps", b["jumps"] == j0 + 1 and b["glides"] == g0 + 1 and gap_ms < 1.0,
            f"30 ms: jumps {j0} → {b['jumps']}, glides stay {b['glides']}, gap {gap_ms:.3f} ms")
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
