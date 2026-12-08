"""Analysis devices (D79): scope, correlation, spectrum, loudness, width show signal while
playing and fall back to silence when stopped."""
import harness as H
from cases import case
from cases import common as C

Q = C.Q
ANALYSIS = ("scope", "correlation", "spectrum", "loudness", "width")
HINT_ISSUE = ("analysis `live` is 'the tap has frames' (src/dsp/analysis.zig:225): with an audio device the "
              "engine taps silence while stopped, so the 'no signal' hint never shows after the first cycle")


def _display(ctx, dev):
    n = H.find(ctx.tree(), f"device_panel.device.{dev}.display")
    v = (n or {}).get("value")
    return n, v if isinstance(v, dict) else {}


def has_signal(kind, v):
    """Readings off the silence floor (the display value, analysis_ui.zig displayValue)."""
    if not v.get("live"):
        return False
    # Thresholds sit well clear of the floor: stopped, the tap carries silence plus decay tails
    # (spectrum peaks near -97 dB measured); the test chord plays around -20 dB.
    if kind == "loudness":
        return v.get("momentary", -200) > -50
    if kind == "spectrum":
        return v.get("peak_db", -200) > -60
    return abs(v.get("correlation", 0)) > 0.2 or abs(v.get("width", 0)) > 0.05


@case("analysis_devices", cap=150, tags=("devices", "audio"), order=50)
def analysis_devices(ctx):
    """Each analysis device: silent when stopped, signal readings while playing, silent again after"""
    m = ctx.m
    med = C.media(ctx, "chord")
    devs = {}
    for kind in ANALYSIS:
        t = C.track(ctx, kind.upper())
        m.call("clip_add", track=t, media=med, start=0, length=8 * Q, name="pad")
        devs[kind] = (t, m.call("device_add", track=t, kind=kind)["created"])
    m.call("transport_loop", on=True, start=0, end=8 * Q)
    for kind, (t, dev) in devs.items():
        with ctx.step(kind, cap=25):
            # select the track on the header's name strip: its centre sits on the gain slider
            hx, hy, hw, hh = H.find(ctx.tree(), f"arrangement.track.{t}.header")["bounds"]
            m.call("ui_click", x=hx + 30, y=hy + 10)
            node = H.wait_until(ctx.run, lambda: _display(ctx, dev)[0], f"{kind} display in the device panel", cap=6)
            ctx.check(H.visible(node), f"{kind}: display visible")
            # all tracks play together in earlier steps: let this meter's window (loudness
            # momentary 400 ms) decay before judging the stopped state
            try:
                H.wait_until(ctx.run, lambda: not has_signal(kind, _display(ctx, dev)[1]), f"{kind} silent while stopped", cap=6)
            except H.StepTimeout:
                pass
            _, v = _display(ctx, dev)
            ctx.check(not has_signal(kind, v), f"{kind}: no signal readings while stopped", v)
            ctx.known_issue(v.get("live") is False, f"{kind}: 'no signal' hint while stopped", HINT_ISSUE, v)
            ctx.needs_audio()
            m.call("transport_locate", tick=0)  # the clips and the loop are at 0..8 beats
            ctx.play(settle=0.4)
            try:
                v = H.wait_until(ctx.run, lambda: (lambda v: v if has_signal(kind, v) else None)(_display(ctx, dev)[1]), f"{kind} shows signal", cap=8)
                ctx.check(True, f"{kind}: signal while playing", v)
            except H.StepTimeout:
                st = m.call("status_get")
                ctx.check(False, f"{kind}: signal while playing", {"display": _display(ctx, dev)[1], "playing": st.get("playing"), "playhead": st.get("playhead"), "meters": st.get("meters")})
                m.call("transport_stop")
                continue
            C.small_shot(ctx, f"analysis-{kind}.png")
            m.call("transport_stop")
            H.wait_until(ctx.run, lambda: not has_signal(kind, _display(ctx, dev)[1]), f"{kind} back to silence", cap=8)
            ctx.check(True, f"{kind}: readings fall back to silence after stop")
