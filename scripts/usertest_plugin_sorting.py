#!/usr/bin/env python3
"""D156 user test: the browser groups plug-ins by format, by maker or by type.

One 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME: the window renders but is never
shown or activated) whose plug-in catalog is a made-up cache file (TDAW_PLUGIN_CACHE): eleven
fictional plug-ins with the metadata the real formats carry (VST3 sub-categories, AU component
types, CLAP features; one cached entry without any). Nothing is scanned, loaded or instantiated
(the bundles do not even exist). Driven over MCP like a user: Plug-Ins in the sidebar, the
grouping menu in the column header, folders opened, the choice remembered across a relaunch.

    zig build -Doptimize=ReleaseFast && python3 scripts/usertest_plugin_sorting.py
Writes docs/tests/plugin-sorting/{report.md, results.json, shots/}.
"""
import json, os, signal, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session, REPO, launch_args  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "plugin-sorting")


def info(fmt, uid, name, vendor, cat, inst=False):
    return {"format": fmt, "uid": uid, "name": name, "vendor": vendor, "version": "1.0.0", "is_instrument": inst,
            "category": cat, "n_in": 0 if inst else 2, "n_out": 2, "path": f"/nonexistent/{name}.{fmt}", "mtime": 1, "size": 1, "probed": False}


CATALOG = [
    info("vst3", "A" * 32, "Mirror EQ", "Northwind Audio", "Fx|EQ"),
    info("vst3", "B" * 32, "Slab Compressor", "Northwind Audio", "Fx|Dynamics"),
    info("vst3", "C" * 32, "Hall 9", "Copperline", "Fx|Reverb"),
    info("vst3", "D" * 32, "Tape Echo", "Copperline", "Fx|Delay"),
    info("vst3", "E" * 32, "Glass Synth", "Northwind Audio", "Instrument|Synth", True),
    info("vst3", "F" * 32, "Grit Box", "Fernway", ""),  # cached before categories, no word in the name: Other
    info("au", "aufx:fzz1:Fern", "Fuzz Pedal", "Fernway", ""),  # AU: type from the uid, subcategory from the name
    info("au", "aumu:smp1:Fern", "Crate Sampler", "Fernway", "", True),
    info("au", "aumi:arp1:Copp", "Step Arp", "Copperline", ""),
    info("clap", "org.example.kit", "Kit 808", "Plain Plugins", "instrument|drum-machine|drum|stereo", True),
    info("clap", "org.example.lim", "Brickwall", "Plain Plugins", "audio-effect|limiter|stereo"),
]


def groups(S):
    out = []
    for n in S.call("ui_get_tree")["nodes"]:
        if n["id"].startswith("browser.group.") :
            out.append((n["name"], n["value"].get("count"), n["value"].get("level"), n["states"].get("expanded"), n["id"]))
    return out


def rows(S):
    return [n["name"] for n in S.call("ui_get_tree")["nodes"] if n["id"].startswith("browser.item.") and n["states"].get("visible")]


def choose(S, label):
    S.call("ui_click", id="browser.group_by")
    t = S.call("ui_get_tree")["nodes"]
    hit = [n for n in t if n["id"].startswith("ctx_menu.item") and n["name"] == label]
    if not hit:
        return False
    S.call("ui_click", id=hit[0]["id"])
    return True


def open_group(S, name):
    for g in groups(S):
        if g[0] == name:
            S.call("ui_click", id=g[4])
            return True
    return False


def main():
    os.makedirs(OUT, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="3daw-ut-plugcache-")
    cache = os.path.join(tmp, "catalog.json")
    json.dump({"version": 2, "plugins": CATALOG, "blocked": []}, open(cache, "w"), indent=1)
    env = {"TDAW_PLUGIN_CACHE": cache}
    with Session("plugin-sorting", OUT, env=env, args=("--offscreen",)) as S:
        run(S, env)
    return S.write_report(
        "Plug-in sorting in the browser (D156)",
        "An offscreen 3DAW with a made-up cached catalog (11 fictional plug-ins: VST3, AU, CLAP; "
        "no scan, nothing loaded) driven over MCP: Plug-Ins in the Live browser, the grouping menu "
        "in the column header (By format / By maker / By type), folders opened, a relaunch.",
        S.data.get("findings", []),
        notes=["Subcategories come from the plug-ins' own metadata: VST3 sub-categories, CLAP "
               "features, the AU component type. AUs carry no subcategory, and neither does a cache "
               "entry made before 3DAW stored categories: those fall back to words in the name, "
               "else Other.",
               "A cached VST3 without a category gets it from its bundle's moduleinfo.json when "
               "there is one (a file read; nothing is scanned or loaded)."])


def run(S, env):
    S.call("workspace_switch", name="arrange_session")
    S.call("ui_click", id="browser.place.plugins")
    S.flush()
    g = groups(S)
    by = {n["id"]: n for n in S.call("ui_get_tree")["nodes"]}.get("browser.group_by")
    S.check("format", "menu.in_header", bool(by) and by["value"]["current"] == "format", f"{by and by['value']}")
    S.check("format", "groups.vst3_au_clap", [x[0] for x in g] == ["VST3", "AU", "CLAP"] and [x[1] for x in g] == [6, 3, 2], f"{[(x[0], x[1]) for x in g]}")
    open_group(S, "VST3")
    r = rows(S)
    S.check("format", "vst3.open.sorted", r == sorted(r, key=str.lower) and len(r) == 6 and "Mirror EQ" in r, f"{r}")
    S.shot("by-format-vst3-open")

    # By maker
    ok = choose(S, "By maker")
    g = groups(S)
    S.check("maker", "menu.choice", ok, "")
    S.check("maker", "groups.makers", [x[0] for x in g] == ["Copperline", "Fernway", "Northwind Audio", "Plain Plugins"], f"{[(x[0], x[1]) for x in g]}")
    open_group(S, "Fernway")
    r = rows(S)
    S.check("maker", "fernway.items", sorted(r) == ["Crate Sampler", "Fuzz Pedal", "Grit Box"], f"{r}")
    S.shot("by-maker-fernway-open")

    # By type: instruments / audio effects / MIDI effects, subcategories
    choose(S, "By type")
    g = groups(S)
    S.check("type", "groups.kinds", [x[0] for x in g] == ["Instruments", "Audio Effects", "MIDI Effects"] and [x[1] for x in g] == [3, 7, 1], f"{[(x[0], x[1]) for x in g]}")
    open_group(S, "Audio Effects")
    g = groups(S)
    subs = [x[0] for x in g if x[2] == 1]
    S.data["audio_effect_subcategories"] = subs
    S.check("type", "effect.subcategories", subs[:-1] == sorted(subs[:-1]) and set(subs) == {"Delay", "Distortion", "Dynamics", "EQ", "Reverb", "Other"} and subs[-1] == "Other",
            f"{[(x[0], x[1]) for x in g if x[2] == 1]}")
    open_group(S, "Dynamics")
    r = rows(S)
    S.check("type", "dynamics.items", sorted(r) == ["Brickwall", "Slab Compressor"], f"{r} (CLAP limiter feature + VST3 Dynamics)")
    open_group(S, "Instruments")
    g = groups(S)
    isubs = [x[0] for x in g if x[2] == 1 and x[0] in ("Drums", "Sampler", "Synth")]
    S.check("type", "instrument.subcategories", sorted(isubs) == ["Drums", "Sampler", "Synth"], f"{[(x[0], x[1], x[2]) for x in g]}")
    S.shot("by-type-open")

    # the right-click menu of the browser offers it too
    lst = [n for n in S.call("ui_get_tree")["nodes"] if n["id"] == "browser.status"]
    S.check("type", "status.plugins_by", bool(lst) and lst[0]["value"].get("plugins_by") == "type", f"{lst and lst[0]['value']}")

    # remembered: browser.zon, then a second launch with the same prefs
    time.sleep(1.5)
    S.call("ui_click", id="browser.place.plugins")  # a frame after the 1 s autosave throttle
    time.sleep(0.5)
    zon = None
    for root, _, files in os.walk(S.home):
        if "browser.zon" in files:
            zon = os.path.join(root, "browser.zon")
    txt = open(zon).read() if zon else ""
    S.check("remembered", "browser.zon", '.plugins_by = "type"' in txt, (zon or "no browser.zon").replace(S.home, "~") + ": " + " ".join(txt.split())[:200])
    p2, m2, _ = launch_args(S.binary, S.home, ("--offscreen",), env)
    try:
        m2.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-plugin-sorting-2", "version": "0"}})
        m2.call("workspace_switch", name="arrange_session")
        m2.call("ui_click", id="browser.place.plugins")
        st = [n for n in m2.call("ui_get_tree")["nodes"] if n["id"] in ("browser.status", "browser.group_by")]
        vals = {n["id"]: n["value"] for n in st}
        S.check("remembered", "relaunch.by_type", vals.get("browser.group_by", {}).get("current") == "type", f"{vals}")
        img = m2.call("ui_screenshot")
        import base64
        fn = f"{S.n_shot + 1:02d}-relaunched-by-type.png"
        open(os.path.join(S.out, "shots", fn), "wb").write(base64.b64decode(img["data"]))
        S.n_shot += 1
        S.shots.append(fn)
    finally:
        p2.send_signal(signal.SIGINT)
        try:
            p2.wait(timeout=20)
        except Exception:
            p2.kill()


if __name__ == "__main__":
    sys.exit(main())
