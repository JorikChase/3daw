"""Alien Studio sample orbs + organism (D65/D78) and the 3die orb launcher next to the palette (D79)."""
import time

import harness as H
from cases import case
from cases import common as C


def _orbs(tree):
    return {n["value"]["media"]: n for n in H.nodes(tree) if n["id"].startswith("orbs.sample.") and isinstance(n.get("value"), dict)}


@case("alien_orbs", cap=90, tags=("ui", "orbs"), order=60)
def alien_orbs(ctx):
    """Alien Studio: one sample orb per media with its analysis, organism acts, look restored on leave"""
    m = ctx.m
    meds = {k: C.media(ctx, k) for k in ("kick", "chord", "noise")}
    with ctx.step("enter Alien Studio"):
        m.call("workspace_switch", name="alien_studio")
        tree = ctx.wait_tree(lambda t: H.visible(H.find(t, "organism")), "organism visible")
        ctx.check(m.call("ui_theme_list")["current"].startswith("alien-studio"), "the workspace brings its look", m.call("ui_theme_list")["current"])
    with ctx.step("sample orbs"):
        orbs = _orbs(tree)
        ctx.check(set(orbs) == set(meds.values()), f"{len(orbs)} orbs = one per imported media", sorted(orbs))
        for k, mid in meds.items():
            v = (orbs.get(mid) or {}).get("value", {})
            ctx.check(abs(v.get("seconds", 0) - C._SECONDS[k]) < 0.05, f"{k} orb: length {v.get('seconds')} s", v)
            ctx.check(H.visible(orbs.get(mid)), f"{k} orb visible")
        cent = {k: orbs[mid]["value"]["centroid"] for k, mid in meds.items() if mid in orbs}
        ctx.check(cent.get("noise", 0) > cent.get("kick", 1), "noise orb brighter (higher centroid) than kick", cent)
        tr = {k: orbs[mid]["value"]["transients"] for k, mid in meds.items() if mid in orbs}
        ctx.check(tr.get("kick", 0) >= 4, "kick orb counts its hits as transients", tr)
        area = H.find(tree, "area.orbs")
        if area and H.visible(area):
            ax, ay, aw, ah = area["bounds"]
            out = [i for i, n in orbs.items() if not (ax - 1 <= n["bounds"][0] and n["bounds"][0] + n["bounds"][2] <= ax + aw + 1)]
            ctx.check(not out, "orbs sit inside the orbs area", out)
        new = C.media(ctx, "sine")
        tree = ctx.wait_tree(lambda t: new in _orbs(t), "an orb appears for newly imported media")
        ctx.check(True, "importing media adds its orb")
    with ctx.step("organism acts"):
        org = H.find(tree, "organism")["value"]
        n0 = org.get("specimens", 0)
        m.call("ui_click", id="organism.act.0")  # Grow
        org2 = ctx.wait_tree(lambda t: H.find(t, "organism")["value"].get("specimens", 0) > n0, "Grow adds specimens")
        ctx.check(True, f"Grow: {n0} -> {H.find(org2, 'organism')['value']['specimens']} specimens")
        mo = H.find(org2, "organism")["value"].get("motion")
        m.call("ui_click", id="organism.act.6")  # Motion cycles
        mo2 = ctx.wait_tree(lambda t: H.find(t, "organism")["value"].get("motion") != mo, "Motion button cycles")
        ctx.check(True, f"Motion: {mo} -> {H.find(mo2, 'organism')['value'].get('motion')}")
        img = C.small_shot(ctx, "alien-studio.png")
        ctx.check(C.not_blank(img), "Alien Studio screenshot has content")
    with ctx.step("leave restores the look"):
        m.call("workspace_switch", name="3daw_default")
        H.wait_until(ctx.run, lambda: m.call("ui_theme_list")["current"] == "classic", "look back to classic", cap=3)
        ctx.check(True, "leaving Alien Studio restores Classic")
        ctx.check(not H.visible_ids(ctx.tree(), "orbs.sample."), "orbs gone with the workspace")


def _open_palette(ctx, text=None):
    ctx.m.call("ui_key", key="space", shift=True)
    t = ctx.wait_tree(lambda t: H.visible(H.find(t, "palette")), "palette open")
    if text:
        ctx.m.call("ui_type", text=text)
        t = ctx.wait_tree(lambda t: (H.find(t, "palette.item.0") or {}).get("name", "").lower().startswith(text), f"top hit '{text}'")
    return t


def _close_palette(ctx):
    for _ in range(2):
        if not H.visible(H.find(ctx.tree(), "palette")):
            return
        ctx.m.call("ui_key", key="escape")
    ctx.wait_tree(lambda t: not H.visible(H.find(t, "palette")), "palette closed")


@case("die_orb_launcher", cap=90, tags=("ui", "orbs", "palette"), order=61)
def die_orb_launcher(ctx):
    """3die orb launcher: dots mirror the top results, arrows walk the ring, Enter/click/drag run"""
    m = ctx.m
    C.demo_song(ctx, bars=1)
    with ctx.step("not shown in Classic"):
        t = _open_palette(ctx)
        ctx.check(not H.visible(H.find(t, "palette.orb")), "Classic palette has no orb launcher")
        _close_palette(ctx)
    m.call("ui_theme_set", id="3die")
    with ctx.step("dots mirror the results"):
        t = _open_palette(ctx)
        ctx.require(H.visible(H.find(t, "palette.orb")) and H.visible(H.find(t, "palette.orb.hub")), "launcher + hub visible in 3die")
        dots = [n for n in H.nodes(t) if n["id"].startswith("palette.orb.") and n["id"][12:].isdigit() and H.visible(n)]
        items = [n for n in H.nodes(t) if n["id"].startswith("palette.item.") and H.visible(n)]
        ctx.check(len(dots) == min(8, len(items)), f"{len(dots)} dots for {len(items)} visible results (max 8)")
        ctx.check([d["name"] for d in dots] == [i["name"] for i in items[:len(dots)]], "dot i = result i", [d["name"] for d in dots])
        hub = H.find(t, "palette.orb.hub")["bounds"]
        cx, cy = hub[0] + hub[2] / 2, hub[1] + hub[3] / 2
        r = [((d["bounds"][0] + d["bounds"][2] / 2 - cx) ** 2 + (d["bounds"][1] + d["bounds"][3] / 2 - cy) ** 2) ** 0.5 for d in dots]
        ctx.check(max(r) - min(r) < 3, "dots sit on a ring around the hub", [round(x, 1) for x in r])
        C.small_shot(ctx, "die-orb-launcher.png")
    with ctx.step("arrows walk the ring"):
        m.call("ui_key", key="right")
        m.call("ui_key", key="right")
        t = ctx.wait_tree(lambda t: H.state(t, "palette.item.2", "selected") is True, "third result lit")
        ctx.check(True, "→ → lights dot 2")
        m.call("ui_key", key="left")
        ctx.wait_tree(lambda t: H.state(t, "palette.item.1", "selected") is True, "second result lit")
        ctx.check(True, "← steps back")
        _close_palette(ctx)
    for how in ("enter", "click", "drag"):
        with ctx.step(f"run 'New track' by {how}"):
            before = len(C.user_tracks(C.project(ctx)))
            t = _open_palette(ctx, "new track")
            dot = H.find(t, "palette.orb.0")
            ctx.require(dot and dot.get("name", "").lower().startswith("new track"), f"{how}: dot 0 is 'New track'", dot and dot.get("name"))
            if how == "enter":
                m.call("ui_key", key="enter")
            elif how == "click":
                m.call("ui_click", id="palette.orb.0")
            else:
                m.call("ui_drag", **{"from": "palette.orb.hub", "to": "palette.orb.0", "steps": 8})
            ctx.wait_tree(lambda t: not H.visible(H.find(t, "palette")), f"{how}: palette closes")
            after = len(C.user_tracks(C.project(ctx)))
            ctx.check(after == before + 1, f"{how}: ran the dot's action", (before, after))
    m.call("ui_theme_set", id="classic")
