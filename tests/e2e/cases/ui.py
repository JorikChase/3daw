"""Looks × layouts, the Shift+Space palette, right-click menus (list and radial)."""
import time

import harness as H
from cases import case
from cases import common as C


def layout_signature(tree):
    """ids + rounded bounds of visible nodes: themes must never change it (ui_theme_set contract)."""
    return {n["id"]: tuple(round(v) for v in n["bounds"]) for n in H.nodes(tree) if H.visible(n) and not n["id"].startswith(C.DYNAMIC_NODES)}


@case("looks_layouts", cap=420, tags=("ui", "looks"), order=10)
def looks_layouts(ctx):
    """Every workspace layout × every look: switch lands, layout untouched by looks, nothing stale"""
    m = ctx.m
    C.demo_song(ctx, bars=4)
    tabs = [t["id"] for t in m.call("workspace_list")["tabs"]]
    looks = [t["id"] for t in m.call("ui_theme_list")["themes"]]
    ctx.require(len(tabs) >= 5 and len(looks) >= 2, f"{len(tabs)} layouts, {len(looks)} looks listed", {"tabs": tabs, "looks": looks})
    first_sig = None
    for ws in tabs:
        with ctx.step(f"layout {ws}", cap=90):
            m.call("ui_theme_set", id="classic")
            m.call("workspace_switch", name=ws)
            t = ctx.wait_tree(lambda t: H.state(t, f"workspace.tab.{ws}", "selected") is True, f"tab {ws} selected")
            ctx.check(m.call("workspace_list")["active"] == ws, f"{ws}: workspace_list.active", m.call("workspace_list")["active"])
            sel = [n["id"] for n in H.nodes(t) if n["id"].startswith("workspace.tab.") and n.get("states", {}).get("selected")]
            ctx.check(sel == [f"workspace.tab.{ws}"], f"{ws}: exactly one tab selected", sel)
            base = layout_signature(t)
            if first_sig is None:
                first_sig = (ws, base)
            ctx.check(len(base) > 20, f"{ws}: {len(base)} visible nodes")
            win = t["window"]
            outside = [i for i, b in base.items() if b[0] + b[2] > win["w"] + 1 or b[1] + b[3] > win["h"] + 1 or b[0] < -1 or b[1] < -1]
            ctx.check(not outside, f"{ws}: no visible node outside the window", outside[:8])
            changed = {}
            for look in looks:
                m.call("ui_theme_set", id=look)
                cur = m.call("ui_theme_list")["current"]
                if cur != look:
                    changed[look] = f"current={cur}"
                    continue
                sig = layout_signature(ctx.tree())
                moved = [i for i in base if i in sig and sig[i] != base[i]]
                gone = [i for i in base if i not in sig]
                if moved or gone:
                    changed[look] = {"moved": moved[:6], "gone": gone[:6]}
            ctx.check(not changed, f"{ws}: all {len(looks)} looks apply and keep ids/bounds", changed)
            m.call("ui_theme_set", id="classic")
            small = C.small_shot(ctx, f"layout-{ws}.png")
            ctx.check(C.not_blank(small), f"{ws}: screenshot is not blank")
    with ctx.step("staleness", cap=30):
        ws, base = first_sig
        m.call("workspace_switch", name=ws)
        again = layout_signature(ctx.wait_tree(lambda t: H.state(t, f"workspace.tab.{ws}", "selected") is True, f"tab {ws}"))
        diff = sorted(set(base.items()) ^ set(again.items()))[:8]
        ctx.check(not diff, f"{ws} after visiting every layout and look: same ids and bounds", diff)


@case("palette", cap=90, tags=("ui",), order=11)
def palette(ctx):
    """Shift+Space palette: opens, filters, runs an action, closes; ⌘K alias; Escape"""
    m = ctx.m
    C.demo_song(ctx, bars=2)
    with ctx.step("open with Shift+Space"):
        m.call("ui_key", key="space", shift=True)
        t = ctx.wait_tree(lambda t: H.visible(H.find(t, "palette")), "palette visible")
        ctx.check(H.state(t, "palette.field", "focused") is True, "search field focused")
        items = H.visible_ids(t, "palette.item.")
        ctx.check(len(items) >= 5, f"default list shows {len(items)} items")
        st = m.call("status_get")
        ctx.check(st.get("playing") is False, "Shift+Space did not start playback")
    with ctx.step("filter + run 'New track'"):
        before = len(C.user_tracks(C.project(ctx)))
        m.call("ui_type", text="new track")
        t = ctx.wait_tree(lambda t: (H.find(t, "palette.item.0") or {}).get("name", "").lower().startswith("new track"), "top hit 'New track'")
        ctx.check(H.state(t, "palette.item.0", "selected") is True, "top hit is selected")
        m.call("ui_key", key="enter")
        ctx.wait_tree(lambda t: not H.visible(H.find(t, "palette")), "palette closes after running")
        after = len(C.user_tracks(C.project(ctx)))
        ctx.check(after == before + 1, "running 'New track' added a track", (before, after))
    with ctx.step("switch look from the palette"):
        m.call("ui_key", key="space", shift=True)
        ctx.wait_tree(lambda t: H.visible(H.find(t, "palette")), "palette visible")
        m.call("ui_type", text="theme console")
        ctx.wait_tree(lambda t: (H.find(t, "palette.item.0") or {}).get("name") == "Theme: Console", "'Theme: Console' on top")
        m.call("ui_key", key="enter")
        H.wait_until(ctx.run, lambda: m.call("ui_theme_list")["current"] == "console", "look = console", cap=3)
        ctx.check(True, "palette switched the look to Console")
        m.call("ui_theme_set", id="classic")
    with ctx.step("⌘K alias, Escape closes, focus returns"):
        m.call("ui_key", key="k", cmd=True)
        ctx.wait_tree(lambda t: H.visible(H.find(t, "palette")), "palette via ⌘K")
        m.call("ui_type", text="zzzz-no-such-command")
        t = ctx.tree()
        ctx.check(not H.visible_ids(t, "palette.item."), "nonsense query: no results", H.visible_ids(t, "palette.item.")[:3])
        m.call("ui_key", key="escape")
        ctx.wait_tree(lambda t: not H.visible(H.find(t, "palette")), "Escape closes the palette")
        ctx.needs_audio()
        m.call("ui_key", key="space")  # plain Space must be transport again once the palette is gone
        H.wait_until(ctx.run, lambda: m.call("status_get").get("playing"), "Space starts playback", cap=3)
        ctx.check(True, "plain Space = play after the palette closed")
        m.call("transport_stop")


def _menu(ctx, x, y):
    ctx.m.call("ui_right_click", x=x, y=y)
    t = ctx.wait_tree(lambda t: H.visible(H.find(t, "ctx_menu")), "context menu open")
    return t, [n for n in H.nodes(t) if n["id"].startswith("ctx_menu.item.") and H.visible(n)]


def _is_column(items):
    xs = {round(n["bounds"][0]) for n in items}
    ys = [n["bounds"][1] for n in items]
    return len(xs) == 1 and ys == sorted(ys)


@case("context_menus", cap=120, tags=("ui",), order=12)
def context_menus(ctx):
    """Right-click menus as list and radial: open on panels, run an item, Escape closes"""
    m = ctx.m
    C.demo_song(ctx, bars=2)
    t = ctx.tree()
    arr = H.find(t, "arrangement")
    ctx.require(arr is not None, "arrangement panel in the tree")
    x, y, w, h = arr["bounds"]
    spot = (x + w * 0.6, y + h * 0.8)  # empty part of the arrangement under the tracks
    for style in ("list", "radial"):
        with ctx.step(f"{style} menu"):
            m.call("ui_menu_style", style=style)
            t, items = _menu(ctx, *spot)
            names = [n.get("name") for n in items]
            ctx.check(len(items) >= 3, f"{style}: {len(items)} items", names)
            ctx.check(any("customi" in (n or "").lower() for n in names), f"{style}: has Customize", names)
            column = _is_column(items)
            ctx.check(column if style == "list" else not column, f"{style}: items laid out as a {'column' if style == 'list' else 'ring'}", [n["bounds"] for n in items])
            C.small_shot(ctx, f"ctx-{style}.png")
            add = next((n for n in items if (n.get("name") or "").lower() == "add audio track"), None)
            if ctx.check(add is not None, f"{style}: 'Add audio track' item", names):
                before = len(C.user_tracks(C.project(ctx)))
                m.call("ui_click", id=add["id"])
                ctx.wait_tree(lambda t: not H.visible(H.find(t, "ctx_menu")), "menu closes after an item")
                after = len(C.user_tracks(C.project(ctx)))
                ctx.check(after == before + 1, f"{style}: item ran (track added)", (before, after))
            _menu(ctx, *spot)
            m.call("ui_key", key="escape")
            ctx.wait_tree(lambda t: not H.visible(H.find(t, "ctx_menu")), "Escape closes the menu")
    with ctx.step("menus on other panels"):
        m.call("ui_menu_style", style="list")
        t = ctx.tree()
        row = next((n for n in H.nodes(t) if n.get("role") == "track" and H.visible(n)), None)
        spots = {}
        for nid in ("browser", "device_panel"):
            node = H.find(t, nid)
            if H.visible(node):
                bx, by, bw, bh = node["bounds"]
                spots[nid] = (bx + bw * 0.5, by + bh * 0.85)
        if row:  # an empty spot at the right end of a track row (looks_pass.py recipe)
            bx, by, bw, bh = row["bounds"]
            spots[row["id"]] = (bx + bw - 80, by + bh / 2)
        opened = {}
        for nid, (sx, sy) in spots.items():
            m.call("ui_right_click", x=sx, y=sy)
            try:
                tt = ctx.wait_tree(lambda t: H.visible(H.find(t, "ctx_menu")), f"menu on {nid}", cap=2)
                opened[nid] = H.find(tt, "ctx_menu").get("name")
            except H.StepTimeout:
                opened[nid] = None
            m.call("ui_key", key="escape")
            ctx.wait_tree(lambda t: not H.visible(H.find(t, "ctx_menu")), "closed")
        ctx.check(opened and all(opened.values()), "right-click opens a menu on every visible panel tried", opened)
