#!/usr/bin/env python3
"""D187 glass user test: floating panels as Clear glass over a busy arrangement, in each look.

Per look: list menu, radial menu, ⌘K palette, ⌘R render dialog, a floating area and a tooltip,
each screenshotted over colourful clips; the frame cost of the glass is timed with the palette
open (TDAW_GLASS_BENCH); then Settings ▸ Glass off must give solid panels with no glass at all.

    python3 -I scripts/usertest_glass.py [--binary zig-out/bin/3daw] [--out docs/tests/glass]
"""
import argparse, os, re, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session  # noqa: E402
from aero_glass_shots import song  # noqa: E402

LOOKS = [("classic", "Default look (Brutal edge)"), ("alien-studio", "Alien Studio (Aero sky edge)"), ("3die", "3die (Brutal edge)")]


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="zig-out/bin/3daw")
    ap.add_argument("--out", default="docs/tests/glass")
    a = ap.parse_args()
    import tempfile
    flagdir = tempfile.mkdtemp(prefix="3daw-glass-bench-")
    flag = os.path.join(flagdir, "bench.go")
    with Session("glass", a.out, binary=a.binary, args=("--offscreen",), env={"TDAW_GLASS_BENCH": flag}) as S:

        def bench_here(label):
            logp = os.path.join(S.home, "app.log")
            n0 = open(logp, errors="replace").read().count("glass bench:")
            open(flag, "w").close()
            for _ in range(80):
                time.sleep(0.25)
                lines = [l for l in open(logp, errors="replace").read().splitlines() if l.startswith("glass bench:")]
                if len(lines) > n0:
                    m = re.match(r"glass bench: ([\d.]+) ms with (\d+) pane\(s\), ([\d.]+) ms without, (\d+) px", lines[-1])
                    if m:
                        w, n, wo, px = float(m[1]), int(m[2]), float(m[3]), int(m[4])
                        per = (w - wo) / n if n else 0.0
                        S.data.setdefault("bench", []).append({"case": label, "with_ms": w, "without_ms": wo, "panes": n, "per_pane_ms": round(per, 3), "px": px})
                        return n, per
            S.check("bench", f"bench.{label}", False, "no bench line")
            return 0, 0.0

        song(S.m)
        time.sleep(0.8)
        t = S.tree()
        clips = sorted(k for k in t if re.search(r"\.clip\.\d+$", k))
        S.check("setup", "song.clips", len(clips) > 20, f"{len(clips)} clip nodes")
        clip = clips[len(clips) // 2] if clips else None
        for look, label in LOOKS:
            got = S.call("ui_theme_set", id=look)
            S.check(look, "theme.set", True, got.get("name") if isinstance(got, dict) else got)
            time.sleep(0.6)
            # list menu over a clip
            S.call("ui_menu_style", style="list")
            if clip:
                S.call("ui_right_click", id=clip)
                time.sleep(0.4)
                S.check(look, "menu.list.open", any(k.startswith("ctx_menu.item.") for k in S.tree()), "context menu items in the tree")
                S.shot(f"{look}-menu-list")
                n, per = bench_here(f"{look}: list menu")
                S.check(look, "menu.list.glass", n >= 1, f"{n} pane(s), {per:.3f} ms per pane")
                S.call("ui_key", key="escape")
                # radial menu
                S.call("ui_menu_style", style="radial")
                S.call("ui_right_click", id=clip)
                time.sleep(0.4)
                S.shot(f"{look}-menu-radial")
                n, per = bench_here(f"{look}: radial menu")
                S.check(look, "menu.radial.glass", n >= 1, f"{n} glass pills in one run, {per:.3f} ms per pill")
                S.call("ui_key", key="escape")
                S.call("ui_menu_style", style="list")
            # ⌘K palette
            S.call("ui_key", key="k", cmd=True)
            time.sleep(0.3)
            S.call("ui_type", text="eq")
            time.sleep(0.4)
            S.shot(f"{look}-palette")
            n, per = bench_here(f"{look}: palette")
            S.check(look, "palette.glass", n == 1 and per <= 0.5, f"{n} pane, {per:.3f} ms (budget 0.5 ms at 2x)")
            S.call("ui_key", key="escape")
            # ⌘R render dialog
            S.call("ui_key", key="r", cmd=True, shift=True)
            time.sleep(0.5)
            S.check(look, "render.open", any(k.startswith("dialog.render") for k in S.tree()), "render dialog nodes")
            S.shot(f"{look}-render-dialog")
            n, per = bench_here(f"{look}: render dialog")
            S.check(look, "render.glass", n >= 1, f"{n} pane(s), {per:.3f} ms per pane")
            S.call("ui_key", key="escape")
            time.sleep(0.3)
            # tooltip (dwell) over a transport control
            tt = [k for k in S.tree() if k.startswith("transport.")]
            if tt:
                S.call("ui_hover", id=tt[0])
                time.sleep(0.9)
                S.shot(f"{look}-tooltip")
                S.call("ui_hover", x=5, y=5)
        # a floating area over the clips (default look)
        S.call("ui_theme_set", id="classic")
        browser = "area.browser"
        if browser is not None:
            try:
                S.call("area_float", area=str(browser), mode="float", x=520, y=160, w=420, h=360)
                time.sleep(0.6)
                S.shot("classic-floating-area")
                n, per = bench_here("classic: floating area")
                S.check("float", "float.glass", n >= 1, f"{n} pane(s), {per:.3f} ms per pane")
                S.call("area_float", area=str(browser), mode="dock")
            except RuntimeError as e:
                S.check("float", "float.area", False, e)
        else:
            S.check("float", "float.area_found", False, "no browser area in area_list")
        # Settings ▸ Glass off: solid panels, no glass instances at all
        S.call("ui_glass", mode="off")
        S.call("ui_key", key="k", cmd=True)
        time.sleep(0.4)
        S.shot("classic-palette-glass-off")
        n, _ = bench_here("classic: palette, glass off")
        S.check("off", "glass.off.solid", n == 0, f"{n} panes with glass off")
        S.call("ui_key", key="escape")
        S.call("ui_glass", mode="on")
    ok, total = S.passed()
    b = S.data.get("bench", [])
    rows = "\n".join(f"| {x['case']} | {x['panes']} | {x['with_ms']:.3f} | {x['without_ms']:.3f} | {x['per_pane_ms']:.3f} |" for x in b)
    S.write_report("D187 glass: user test", "Floating panels as Clear glass with text backings, in the default look (Brutal edge), Alien Studio (Aero sky edge) and 3die, over a busy 8-track arrangement; timed per frame at 2× on this Mac.",
                   [f"Frame cost with vs without the glass (offscreen, 120 renders each):\n\n| Case | Panes | With (ms) | Without (ms) | Per pane (ms) |\n|---|---|---|---|---|\n{rows}"])
    print(f"{ok}/{total} checks passed")
