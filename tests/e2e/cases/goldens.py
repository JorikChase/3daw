"""Pixel goldens for key screens in Classic and Console (tests/e2e/goldens/<look>/<screen>.png).

Screens are built from a fixed song, at the fixed window size (--size 1440x900), stopped at
tick 0, with clocks/meters/CPU masked (common.DYNAMIC_NODES). Tolerance: a pixel differs when a
channel moves by more than 24/255; a screen fails when more than 0.6 % of its pixels differ.
Refresh after an intended visual change: `zig build e2e -- --only goldens --update-goldens`."""
import time

import harness as H
from cases import case
from cases import common as C

Q = C.Q
LOOKS = ("classic", "console")


def _settle(ctx, s=0.6):
    """Let transitions finish (longest motion token < 400 ms) and park the pointer off the UI."""
    time.sleep(s)


def _song(ctx):
    m = ctx.m
    d = C.demo_song(ctx, bars=4)
    m.call("device_add", track=d["tracks"][1], kind="eq")
    s1 = m.call("scene_add", name="Verse")["created"]
    m.call("session_clip_add", track=d["tracks"][0], scene=s1, length=4 * Q, media=d["media"]["kick"], name="loop")
    m.call("transport_locate", tick=0)
    return d


def _reset(ctx):
    m = ctx.m
    for _ in range(3):
        m.call("ui_key", key="escape")
    m.call("workspace_switch", name="3daw_default")


SCREENS = ("arrangement", "session", "mixer", "palette", "context_menu")


def _show(ctx, screen, d):
    m = ctx.m
    if screen == "arrangement":
        m.call("ui_click", id=f"arrangement.track.{d['tracks'][1]}.header")  # device panel shows the EQ
    elif screen == "session":
        m.call("workspace_switch", name="arrange_session")
        if not H.visible(H.find(ctx.tree(), "session")):
            m.call("area_set", area="area.main", editor="session")
        ctx.wait_tree(lambda t: H.visible(H.find(t, "session")), "session visible")
    elif screen == "mixer":
        m.call("workspace_switch", name="edit_mix")
    elif screen == "palette":
        m.call("ui_key", key="space", shift=True)
        m.call("ui_type", text="eq")
        ctx.wait_tree(lambda t: H.visible(H.find(t, "palette.item.0")), "palette results")
    elif screen == "context_menu":
        arr = H.find(ctx.tree(), "arrangement")
        x, y, w, h = arr["bounds"]
        m.call("ui_right_click", x=x + w * 0.6, y=y + h * 0.8)
        ctx.wait_tree(lambda t: H.visible(H.find(t, "ctx_menu")), "menu open")


@case("goldens", cap=240, tags=("pixels",), order=90)
def goldens(ctx):
    """Pixel goldens: arrangement, session, mixer, palette, context menu × Classic, Console"""
    m = ctx.m
    win = ctx.tree()["window"]
    if (win["w"], win["h"]) != (1440, 900):
        raise H.Skip(f"goldens are for --size 1440x900 (window is {win['w']}x{win['h']})")
    d = _song(ctx)
    for look in LOOKS:
        m.call("ui_theme_set", id=look)
        for screen in SCREENS:
            with ctx.step(f"{look}/{screen}", cap=40):
                _reset(ctx)
                _show(ctx, screen, d)
                _settle(ctx)
                C.golden(ctx, look, screen)
        _reset(ctx)
    m.call("ui_theme_set", id="classic")
