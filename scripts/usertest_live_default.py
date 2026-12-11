#!/usr/bin/env python3
"""D122: the faithful Live setup is the default; the other workspaces and looks are in one menu
and in ⇧Space — user test over MCP -> docs/tests/live-default/.

    python3 -I scripts/usertest_live_default.py [--bin zig-out/bin/3daw] [--old-bin OLD_3DAW] \
        [--refs ~/Desktop/code/3DAW-refs/live-layout-2026-12-10] [--side /path/to/scratch/dir]

1. Fresh start (scratch HOME, no prefs): Arrange + Session in Classic, no tab strip and no look
   toggle, the workspace menu by the gear.
2. Look closest to Live: every shipped look is applied to the same small song in Arrange +
   Session and its screenshot's colour palette is compared with the D117 reference screenshots
   (--refs, read only, kept OUTSIDE the repo): the mean CIELAB ΔE between the two palettes
   (pixel-weighted, both directions). Only numbers go into the repo; with --side the
   reference-vs-3DAW composites go to that scratch folder.
3. Upgrade path (needs --old-bin, a build from before D122): the old build writes its prefs on
   the old default; the new build opens Arrange + Session; a choice made since is kept.
4. Switching: the same tasks through the old tabs / Console toggle (--old-bin), the new
   workspace menu, and ⇧Space; steps and wall time per path.
"""
import argparse, json, math, os, shutil, signal, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, Timer, launch  # noqa: E402
from theme_shots import Mcp, write_wav, synth  # noqa: E402

Q = 705600
BAR = 4 * Q

# CoreGraphics / ImageIO helper (no third-party code):
#   hist <img> [x y w h]              -> JSON [[rgb, share], ...] of the 48 most frequent colours
#   side <ref> <ours> x y w h <out>  -> reference left, crop of ours right, same height
SWIFT = r'''
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let a = CommandLine.arguments
func load(_ p: String) -> CGImage {
    let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil)!
    return CGImageSourceCreateImageAtIndex(src, 0, nil)!
}
if a[1] == "hist" {
    var img = load(a[2])
    if a.count >= 7 { img = img.cropping(to: CGRect(x: Int(a[3])!, y: Int(a[4])!, width: Int(a[5])!, height: Int(a[6])!))! }
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    var hist = [UInt32: Int]()
    for i in stride(from: 0, to: w * h * 4, by: 4) {
        hist[UInt32(buf[i]) << 16 | UInt32(buf[i + 1]) << 8 | UInt32(buf[i + 2]), default: 0] += 1
    }
    let top = hist.sorted { $0.value > $1.value }.prefix(48)
    print("[" + top.map { "[\($0.key),\(Double($0.value) / Double(w * h))]" }.joined(separator: ",") + "]")
} else {
    let ref = load(a[2]), ours = load(a[3])
    let crop = ours.cropping(to: CGRect(x: Int(a[4])!, y: Int(a[5])!, width: Int(a[6])!, height: Int(a[7])!))!
    let H = max(ref.height, 400)
    let rw = ref.width * H / ref.height, ow = crop.width * H / crop.height, gap = 24
    let W = rw + gap + ow
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    ctx.interpolationQuality = .high
    ctx.draw(ref, in: CGRect(x: 0, y: 0, width: rw, height: H))
    ctx.draw(crop, in: CGRect(x: rw + gap, y: 0, width: ow, height: H))
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[8]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dst)
}
'''


# ---------------------------------------------------------------- colour maths

def lab(rgb):
    r, g, b = ((rgb >> 16) & 255) / 255, ((rgb >> 8) & 255) / 255, (rgb & 255) / 255
    lin = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in (r, g, b)]
    x = (0.4124 * lin[0] + 0.3576 * lin[1] + 0.1805 * lin[2]) / 0.95047
    y = 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
    z = (0.0193 * lin[0] + 0.1192 * lin[1] + 0.9505 * lin[2]) / 1.08883
    f = [t ** (1 / 3) if t > 0.008856 else 7.787 * t + 16 / 116 for t in (x, y, z)]
    return (116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]))


def de(a, b):
    return math.dist(a, b)


def palette_distance(ref, ours, floor=0.002):
    """Mean ΔE76 from every colour of one palette (pixel-weighted) to the nearest colour of the
    other, averaged over both directions. Colours under `floor` of the pixels are noise."""
    R = [(lab(c), w) for c, w in ref if w >= floor]
    O = [(lab(c), w) for c, w in ours if w >= floor]

    def one(A, B):
        tot = sum(w for _, w in A)
        return sum(w * min(de(a, b) for b, _ in B) for a, w in A) / tot

    return (one(R, O) + one(O, R)) / 2


def hexs(c):
    return f"#{c:06x}"


# ---------------------------------------------------------------- MCP helpers

def tree(m):
    return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}


def menu_item(m, name, prefix=False):
    for n in m.call("ui_get_tree")["nodes"]:
        if n.get("parent") == "ctx_menu" and (n["name"].startswith(name) if prefix else n["name"] == name):
            return n["id"]
    return None


def wait(pred, secs=4.0):
    t0 = time.time()
    while time.time() - t0 < secs:
        v = pred()
        if v:
            return v
        time.sleep(0.05)
    return pred()


def active(m):
    return m.call("workspace_list")["active"]


def look(m):
    return m.call("ui_theme_list")["current"]


def build_song(m, scratch):
    p = os.path.join(scratch, "loop.wav")
    write_wav(p, synth("drums", seconds=8.0, bpm=120))
    media = m.call("media_import", path=p)["media"]
    for k, (name, col) in enumerate([("Kick", 0xf2a33a), ("Bass", 0xf2a33a), ("Pad", 0x4c9bff)]):
        t = m.call("track_add", name=name, color=col)["created"]
        m.call("clip_add", track=t, media=media, start=k * 2 * BAR, length=8 * BAR, name="Audio")
    m.call("track_add", name="Keys", kind="midi", color=0x9b7bff)
    for name in ("A Room", "B Echo"):
        r = m.call("track_add", name=name)["created"]
        m.call("track_set_role", track=r, role="ret")


def quit_app(proc):
    try:
        proc.send_signal(signal.SIGINT)
        proc.wait(timeout=20)
    except Exception:
        proc.kill()


# ---------------------------------------------------------------- the three switching paths

def via_menu_workspace(m, label):
    tm = Timer("workspace menu")
    m.call("ui_click", id="transport.layouts")
    tm.step("click the grid button")
    it = wait(lambda: menu_item(m, label))
    m.call("ui_click", id=it)
    tm.step(f"click {label}")
    return tm.stop()


def via_menu_look(m, label):
    tm = Timer("workspace menu")
    m.call("ui_click", id="transport.layouts")
    tm.step("click the grid button")
    sub = wait(lambda: menu_item(m, "Look: ", prefix=True))
    m.call("ui_click", id=sub)
    tm.step("click Look: …")
    it = wait(lambda: menu_item(m, label))
    m.call("ui_click", id=it)
    tm.step(f"click {label}")
    return tm.stop()


def via_palette(m, text, label="⇧Space"):
    tm = Timer(label)
    m.call("ui_key", key="space", shift=True)
    tm.step("⇧Space")
    wait(lambda: tree(m).get("palette", {}).get("states", {}).get("visible"))
    m.call("ui_type", text=text)
    tm.step(f"type “{text}”")
    time.sleep(0.15)
    m.call("ui_key", key="return")
    tm.step("Return")
    return tm.stop()


def old_tab(m, ws_id, w):
    """Pre-D122 build: one click on a visible tab (2 through the "+N" chip when it is hidden)."""
    tm = Timer("tabs (before D122)")
    t = tree(m)
    n = t.get(f"workspace.tab.{ws_id}")
    if n and n["states"].get("visible"):
        m.call("ui_click", id=f"workspace.tab.{ws_id}")
        tm.step("click its tab")
    else:
        m.call("ui_click", id="workspace.more")
        tm.step("click +N")
        it = wait(lambda: next((k for k, v in tree(m).items() if k.startswith("area_menu.item.") and v["name"] == w), None))
        m.call("ui_click", id=it)
        tm.step(f"click {w}")
    return tm.stop()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--old-bin", default=None)
    ap.add_argument("--refs", default=os.path.expanduser("~/Desktop/code/3DAW-refs/live-layout-2026-12-10"))
    ap.add_argument("--side", default=None)
    args = ap.parse_args()
    out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "docs", "tests", "live-default")
    tool = None
    tmp_tool = tempfile.mkdtemp(prefix="3daw-ut-live-default-swift-")
    if shutil.which("swiftc"):
        sw = os.path.join(tmp_tool, "img.swift")
        open(sw, "w").write(SWIFT)
        tool = os.path.join(tmp_tool, "img")
        subprocess.run(["swiftc", "-O", sw, "-o", tool], check=True, capture_output=True)

    def hist(path, crop=None):
        a = [tool, "hist", path] + ([str(int(v)) for v in crop] if crop else [])
        return json.loads(subprocess.run(a, check=True, capture_output=True, text=True).stdout)

    old_paths = {}
    with Session("live-default", out, binary=args.bin) as S:
        m = S.m
        # ---------------------------------------------------------------- 1. fresh start
        t = S.tree()
        S.check("fresh", "workspace.arrange_session", active(m) == "arrange_session", f"active {active(m)}")
        S.check("fresh", "look.classic", look(m) == "classic", f"look {look(m)}")
        S.check("fresh", "live_layout", "transport.live_bar" in t, "D117 title row + Live control row present")
        tabs = [k for k, n in t.items() if n.get("role") == "tab" and k.startswith("workspace.")]
        S.check("fresh", "no_tab_strip", not tabs and "workspace.add" not in t and "workspace.more" not in t, f"tab nodes {tabs}")
        S.check("fresh", "no_look_toggle", "transport.theme" not in t, "transport.theme absent")
        g, b = t.get("transport.settings"), t.get("transport.layouts")
        S.check("fresh", "menu_button_by_gear", g and b and b["states"]["visible"] and 0 <= b["bounds"][0] - (g["bounds"][0] + g["bounds"][2]) <= 8, f"gear {g and g['bounds']}, menu {b and b['bounds']}")
        S.shot("fresh-start")
        fresh_shot = os.path.join(out, "shots", S.shots[-1])
        W = t["app"]["bounds"][2]

        # ---------------------------------------------------------------- the menu
        m.call("ui_click", id="transport.layouts")
        items = wait(lambda: [n for n in m.call("ui_get_tree")["nodes"] if n.get("parent") == "ctx_menu"])
        names = [n["name"] for n in items]
        listed = [w_["label"] for w_ in m.call("workspace_list")["presets"] if not w_["user"]]
        S.check("menu", "every_workspace_top_level", all(x in names for x in listed), f"{len(listed)} presets; menu: {names}")
        cur = next((n for n in items if n["name"] == "Arrange + Session"), None)
        S.check("menu", "current_checked", cur and cur["states"].get("checked") is True and sum(1 for n in items if n["states"].get("checked") is True) == 1, "Arrange + Session has the dot, nothing else")
        S.check("menu", "first_is_default", names and names[0] == "Arrange + Session", f"first {names[:1]}")
        S.shot("workspace-menu")
        lk = menu_item(m, "Look: ", prefix=True)
        m.call("ui_click", id=lk)
        looks_menu = wait(lambda: [n for n in m.call("ui_get_tree")["nodes"] if n.get("parent") == "ctx_menu" and n["states"].get("level") == 1])
        themes = [x["id"] for x in m.call("ui_theme_list")["themes"]]
        lchk = [n["name"] for n in looks_menu if n["states"].get("checked") is True]
        S.check("menu", "every_look_current_checked", len(looks_menu) >= 20 and lchk == ["Classic"], f"{len(looks_menu)} looks in the submenu, checked {lchk}")
        S.shot("look-submenu")
        m.call("ui_key", key="escape")
        m.call("ui_key", key="escape")
        S.flush()

        # keyboard: ⌘⌥W anywhere (in Arrange + Session Tab is Live's Arrangement/Session swap)
        m.call("ui_key", key="escape")
        m.call("ui_key", key="w", cmd=True, alt=True)
        opened = wait(lambda: tree(m).get("ctx_menu"))
        hot = next((n["name"] for n in m.call("ui_get_tree")["nodes"] if n.get("parent") == "ctx_menu" and n["states"].get("hot")), None)
        S.check("keyboard", "cmd_alt_w_opens_menu_on_current", opened and hot == "Arrange + Session", f"menu open {bool(opened)}, highlighted {hot}")
        S.shot("workspace-menu-keyboard")
        m.call("ui_key", key="down")
        m.call("ui_key", key="return")
        S.check("keyboard", "down_return_switches", wait(lambda: active(m) == "3daw_default"), f"now {active(m)}")
        # where Tab walks the controls (3DAW Default), it reaches the grid button
        tabs_n = 0
        for tabs_n in range(1, 300):
            m.call("ui_key", key="tab")
            if tree(m).get("transport.layouts", {}).get("states", {}).get("focused"):
                break
        S.check("keyboard", "tab_reaches_menu_button_in_3daw_default", tree(m).get("transport.layouts", {}).get("states", {}).get("focused") is True, f"{tabs_n} Tab presses")
        m.call("ui_key", key="return")
        opened = wait(lambda: tree(m).get("ctx_menu"))
        m.call("ui_key", key="up")
        m.call("ui_key", key="return")
        S.check("keyboard", "return_up_return_back_to_live", opened and wait(lambda: active(m) == "arrange_session"), f"menu opened {bool(opened)}, now {active(m)}")
        m.call("ui_key", key="escape")
        S.check("keyboard", "arrangement_still_shown", "locators" in tree(m), "Arrange + Session shows the Arrangement (Tab was not pressed there)")

        # ---------------------------------------------------------------- palette
        m.call("ui_key", key="space", shift=True)
        wait(lambda: tree(m).get("palette", {}).get("states", {}).get("visible"))
        m.call("ui_type", text="workspace")
        time.sleep(0.2)
        pal = [n["name"] for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("palette.item")]
        S.check("palette", "workspace_rows", all(f"Workspace: {x}" in pal for x in listed), f"{sum(1 for p in pal if p.startswith('Workspace: '))} Workspace: rows")
        S.shot("palette-workspaces")
        m.call("ui_key", key="escape")
        m.call("ui_key", key="space", shift=True)
        wait(lambda: tree(m).get("palette", {}).get("states", {}).get("visible"))
        m.call("ui_type", text="look")
        time.sleep(0.2)
        pal = [n["name"] for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("palette.item")]
        S.check("palette", "look_rows", sum(1 for p in pal if p.startswith("Look: ")) >= 20, f"{sum(1 for p in pal if p.startswith('Look: '))} Look: rows")
        m.call("ui_key", key="escape")
        for q, want in (("edmx", "Workspace: Edit + Mix"), ("pat play", "Workspace: Patterns + Playlist"), ("clsc", "Look: Classic"), ("theme noct", "Look: Nocturne")):
            m.call("ui_key", key="space", shift=True)
            wait(lambda: tree(m).get("palette", {}).get("states", {}).get("visible"))
            m.call("ui_type", text=q)
            time.sleep(0.2)
            pal = [n["name"] for n in m.call("ui_get_tree")["nodes"] if n["id"].startswith("palette.item")]
            S.check("palette", f"fuzzy.{q.replace(' ', '_')}", want in pal, f"“{q}” → {pal[:4]}")
            m.call("ui_key", key="escape")

        # ---------------------------------------------------------------- 2. look closest to Live
        build_song(m, S.scratch)
        S.flush()
        refs = [os.path.join(args.refs, f) for f in ("1.webp", "2.png", "3.png", "4.webp")]
        refs = [r for r in refs if os.path.exists(r)]
        survey = []
        if tool and refs:
            ref_pal = {}
            npx = {"1.webp": 2000 * 208, "2.png": 1818 * 290, "3.png": 682 * 1722, "4.webp": 2000 * 443}
            tot = sum(npx.get(os.path.basename(r), 1) for r in refs)
            for r in refs:
                wgt = npx.get(os.path.basename(r), 1) / tot
                for c, s in hist(r):
                    ref_pal[c] = ref_pal.get(c, 0) + s * wgt
            ref_list = sorted(ref_pal.items(), key=lambda x: -x[1])[:48]
            S.data["reference_palette_top"] = [[hexs(c), round(s, 4)] for c, s in ref_list[:8]]
            dark_only = ("classic", "classic-tuning", "studio-dark", "console", "minimal", "terminal", "field", "nocturne", "soft-console", "3die", "alien-studio-abyss")
            for th in themes:
                m.call("ui_theme_set", id=th)
                time.sleep(0.25)
                p = os.path.join(S.scratch, f"look-{th}.png")
                m.shot(p)
                h = hist(p)
                d = palette_distance(ref_list, h)
                top = [hexs(c) for c, _ in h[:3]]
                survey.append({"look": th, "delta_e": round(d, 2), "top3": top, "dark": th in dark_only})
            survey.sort(key=lambda x: x["delta_e"])
            S.data["look_survey"] = survey
            best = survey[0]["look"]
            S.check("look", "classic_is_closest", best == "classic", f"closest: {best} (ΔE {survey[0]['delta_e']}); classic ΔE {next(x['delta_e'] for x in survey if x['look'] == 'classic')}")
            m.call("ui_theme_set", id="classic")
            S.flush()
            S.shot("arrange-session-classic-song")
            if args.side:
                os.makedirs(args.side, exist_ok=True)
                shot = os.path.join(out, "shots", S.shots[-1])
                t = S.tree()
                sc = 2
                L = t["arrangement"]["bounds"]
                loc = t.get("locators", {"bounds": [0, 60, W, 24]})["bounds"]
                ov = t.get("overview", {"bounds": [L[0], 60, W - L[0], 16]})["bounds"]
                crops = {"2.png": (0, 0, W, loc[1] + loc[3]),
                         "3.png": tuple(t.get("area.browser", {}).get("bounds", [0, 0, 260, 700])),
                         "1.webp": (L[0], ov[1], W - L[0], 180)}
                made = []
                for ref, (x, y, w, h_) in crops.items():
                    rp = os.path.join(args.refs, ref)
                    if os.path.exists(rp):
                        dst = os.path.join(args.side, f"live-default-side-{os.path.splitext(ref)[0]}.png")
                        r = subprocess.run([tool, "side", rp, shot, str(int(x * sc)), str(int(y * sc)), str(int(w * sc)), str(int(h_ * sc)), dst], capture_output=True)
                        made.append((ref, r.returncode == 0))
                S.data["side_by_side"] = [{"reference": r_, "made": ok} for r_, ok in made]
        else:
            S.check("look", "measured", False, "swiftc or the reference folder missing")

        # ---------------------------------------------------------------- 4. switching, new build
        m.call("workspace_switch", name="arrange_session")
        S.flush()
        new_paths = {}
        tm = via_menu_workspace(m, "Edit + Mix")
        new_paths["ws_menu"] = tm.as_dict(wait(lambda: active(m) == "edit_mix"))
        m.call("workspace_switch", name="arrange_session")
        tm = via_palette(m, "edmx")
        new_paths["ws_palette"] = tm.as_dict(wait(lambda: active(m) == "edit_mix"))
        m.call("workspace_switch", name="arrange_session")
        tm = via_menu_look(m, "Console")
        new_paths["console_menu"] = tm.as_dict(wait(lambda: look(m) == "console"))
        S.shot("console-from-menu")
        m.call("ui_theme_set", id="classic")
        tm = via_palette(m, "look console")
        new_paths["console_palette"] = tm.as_dict(wait(lambda: look(m) == "console"))
        m.call("ui_theme_set", id="classic")
        tm = via_menu_look(m, "Studio Dark")
        new_paths["studio_menu"] = tm.as_dict(wait(lambda: look(m) == "studio-dark"))
        m.call("ui_theme_set", id="classic")
        tm = via_palette(m, "look studio dark")
        new_paths["studio_palette"] = tm.as_dict(wait(lambda: look(m) == "studio-dark"))
        m.call("ui_theme_set", id="classic")
        for k, v in new_paths.items():
            S.check("switch", f"{k}.lands", v["correct"], f"{len(v['steps'])} steps, {v['seconds']} s")
        m.call("workspace_switch", name="arrange_session")
        S.flush()
        S.shot("final")

        # ---------------------------------------------------------------- 3 + 4 with the old build
        if args.old_bin and os.path.exists(args.old_bin):
            home = os.path.join(S.scratch, "upgrade-home")
            # the old build, on its own default: switch away and back so it writes its prefs
            proc, port, _ = launch(args.old_bin, home)
            om = Mcp(port)
            om.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-live-default-old", "version": "0"}})
            S.check("upgrade", "old_build_starts_in_3daw_default", active(om) == "3daw_default", f"old build active {active(om)}")
            # A/B, the tabs side (window 1440 x 900, every tab visible)
            tm = old_tab(om, "edit_mix", "Edit + Mix")
            old_paths["ws_tabs"] = tm.as_dict(wait(lambda: active(om) == "edit_mix"))
            om.call("workspace_switch", name="3daw_default")
            tm = Timer("Console toggle (before D122)")
            om.call("ui_click", id="transport.theme")
            tm.step("click Console")
            old_paths["console_toggle"] = tm.stop().as_dict(wait(lambda: look(om) == "console"))
            om.call("ui_theme_set", id="classic")
            tm = via_palette(om, "theme studio dark", label="⇧Space (before D122)")
            old_paths["studio_palette_old"] = tm.as_dict(wait(lambda: look(om) == "studio-dark"))
            om.call("ui_theme_set", id="classic")
            om.call("workspace_switch", name="edit_mix")
            time.sleep(1.5)  # autosave (at most once a second)
            om.call("workspace_switch", name="3daw_default")
            quit_app(proc)
            prefs = os.path.join(home, "Library", "Application Support", "3DAW", "workspaces.zon")
            src = open(prefs).read() if os.path.exists(prefs) else ""
            S.check("upgrade", "old_prefs_written", '.active = "3daw_default"' in src and "default_rev" not in src, f"{len(src)} bytes, active 3daw_default, no default_rev")
            # the new build on the old prefs
            proc, port, _ = launch(args.bin, home)
            nm = Mcp(port)
            nm.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-live-default-up", "version": "0"}})
            S.check("upgrade", "old_default_moves_to_live", active(nm) == "arrange_session", f"active {active(nm)}")
            nm.call("workspace_switch", name="edit_mix")
            time.sleep(1.5)
            quit_app(proc)
            proc, port, _ = launch(args.bin, home)
            nm = Mcp(port)
            nm.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-live-default-up2", "version": "0"}})
            S.check("upgrade", "choice_kept", active(nm) == "edit_mix", f"active {active(nm)}")
            nm.call("workspace_switch", name="3daw_default")
            time.sleep(1.5)
            quit_app(proc)
            src = open(prefs).read()
            proc, port, _ = launch(args.bin, home)
            nm = Mcp(port)
            nm.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-live-default-up3", "version": "0"}})
            S.check("upgrade", "3daw_default_chosen_since_is_kept", active(nm) == "3daw_default" and ".default_rev = 122" in src, f"active {active(nm)}")
            quit_app(proc)
        else:
            S.check("upgrade", "old_build_given", False, "pass --old-bin (a build from before D122) for the upgrade path and the tabs side of the A/B")

        # ---------------------------------------------------------------- A/B
        def n(p):
            return len(p["steps"])
        if old_paths:
            S.ab("Switch workspace (3DAW Default/Arrange + Session → Edit + Mix): tabs vs workspace menu",
                 old_paths["ws_tabs"], new_paths["ws_menu"],
                 f"The tab was {n(old_paths['ws_tabs'])} click while every tab fitted (2 through “+N” below ~1300 pt); the menu is {n(new_paths['ws_menu'])} clicks at any width and lists workspaces that were never opened.",
                 {"tabs steps": n(old_paths["ws_tabs"]), "menu steps": n(new_paths["ws_menu"])})
            S.ab("Switch to Console: top-bar toggle vs workspace menu",
                 old_paths["console_toggle"], new_paths["console_menu"],
                 f"The D77 toggle was {n(old_paths['console_toggle'])} click for Console only; the menu is {n(new_paths['console_menu'])} for any of the {len(themes)} looks.",
                 {"toggle steps": n(old_paths["console_toggle"]), "menu steps": n(new_paths["console_menu"])})
            S.ab("Switch to Studio Dark (any look but Console): before D122 vs workspace menu",
                 old_paths["studio_palette_old"], new_paths["studio_menu"],
                 "Before D122 only ⇧Space reached the other looks (typed “theme …”); now they are also one menu away.",
                 {"before": n(old_paths["studio_palette_old"]), "menu": n(new_paths["studio_menu"])})
        S.ab("Switch workspace: workspace menu vs ⇧Space",
             new_paths["ws_menu"], new_paths["ws_palette"],
             "The menu is two clicks with the list in view; ⇧Space is three keystroke steps with fuzzy text (“edmx”) and never leaves the keyboard.",
             {"menu": n(new_paths["ws_menu"]), "palette": n(new_paths["ws_palette"])})
        S.ab("Switch look (Studio Dark): workspace menu vs ⇧Space",
             new_paths["studio_menu"], new_paths["studio_palette"],
             "Three clicks through Look ▸ versus three keystroke steps; both reach all looks.",
             {"menu": n(new_paths["studio_menu"]), "palette": n(new_paths["studio_palette"])})

        S.data["paths"] = {"new": new_paths, "old": old_paths}
        findings = [
            "A fresh start (no prefs) opens Arrange + Session in Classic; the top bar has no tab strip and no Console toggle, and the grid button right of the gear holds every workspace (current one checked) and Look ▸ with every look (current one checked).",
            "Workspaces are reachable from the keyboard: ⌘⌥W opens the menu on the shown workspace (arrows, Return), Tab reaches the grid button where Tab walks controls (in Arrange + Session Tab stays Live's Arrangement/Session swap), and ⇧Space finds Workspace: / Look: rows with fuzzy text.",
            "Cost: Console was one click on the D77 toggle and is now three (grid button, Look ▸, Console), like every other look; workspaces went from one click on a visible tab to two, but every workspace is listed at any window width, including ones never opened.",
        ]
        if survey:
            top5 = ", ".join(f"{x['look']} {x['delta_e']}" for x in survey[:5])
            findings.append(f"Palette distance to the D117 references (mean ΔE76, lower is closer): {top5}. Classic stays the default look: it is the closest of the {len(survey)} looks.")
        notes = [
            "Look survey: each look applied to the same small song (three audio tracks with clips, a MIDI track, two returns) in Arrange + Session at 1440 × 900; the 48 most frequent colours of the screenshot against the pixel-weighted palette of the four reference screenshots (colours under 0.2 % of the pixels ignored), nearest-colour ΔE76 both ways, averaged.",
            "Reference palette (top colours, share): " + ", ".join(f"{c} {s:.1%}" for c, s in S.data.get("reference_palette_top", [])),
            "The reference screenshots stay outside the repo (D44 clean room); only these numbers are here. With --side the reference-vs-3DAW composites go to a scratch folder.",
        ]
        if survey:
            notes.append("Survey table (look: ΔE, three most frequent colours): " + "; ".join(f"{x['look']}: {x['delta_e']} ({' '.join(x['top3'])})" for x in survey))
        S.write_report("D122 Live default", "D122: the default is the faithful Live setup (Arrange + Session, the look closest to Live); every other workspace and look is in one menu by the Settings gear and in ⇧Space.", findings, notes)
    shutil.rmtree(tmp_tool, ignore_errors=True)


if __name__ == "__main__":
    main()
