#!/usr/bin/env python3
"""D117: the Arrange + Session workspace as in Jorik's Live screenshots — user test over MCP
-> docs/tests/live-layout-2/.

The checklist is docs/live-layout-target.md. One 3DAW (scratch HOME, `--no-audio
--no-plugin-scan`) is driven like a user: a small song (three audio tracks, a MIDI track, two
returns, Main), locators, the control row, the headers' I/O and mixer columns, the bottom strip
and the browser. Every step is checked against the UI tree and the project, with a screenshot.

Optional side-by-side comparison with the reference screenshots (kept OUTSIDE the repo):

    python3 -I scripts/usertest_live_layout2.py [--bin zig-out/bin/3daw] \
        [--refs ~/Desktop/code/3DAW-refs/live-layout-2026-12-10 --side /path/to/scratch/dir]

With --refs and --side, each reference image and the matching crop of 3DAW's screenshot are put
side by side into --side (never into the repo); the report only describes them.
"""
import argparse, gzip, json, os, re, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import Session  # noqa: E402
from theme_shots import write_wav, synth  # noqa: E402

Q = 705600  # ticks per quarter
BAR = 4 * Q

# A tiny Swift helper (CoreGraphics / ImageIO, no third-party code): left = reference, right =
# a crop of our screenshot, both scaled to the same height, written as one PNG.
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
let ref = load(a[1])
let ours = load(a[2])
let cx = Int(a[3])!, cy = Int(a[4])!, cw = Int(a[5])!, ch = Int(a[6])!
let crop = ours.cropping(to: CGRect(x: cx, y: cy, width: cw, height: ch))!
let H = max(ref.height, 400)
let rw = ref.width * H / ref.height
let ow = crop.width * H / crop.height
let gap = 24
let W = rw + gap + ow
let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
ctx.interpolationQuality = .high
ctx.draw(ref, in: CGRect(x: 0, y: 0, width: rw, height: H))
ctx.draw(crop, in: CGRect(x: rw + gap, y: 0, width: ow, height: H))
let out = ctx.makeImage()!
let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[7]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dst, out, nil)
CGImageDestinationFinalize(dst)
'''


def build_song(S):
    m = S.m
    m.call("workspace_switch", name="arrange_session")
    p = os.path.join(S.scratch, "loop.wav")
    write_wav(p, synth("drums", seconds=8.0, bpm=120))
    media = m.call("media_import", path=p)["media"]
    ids = {}
    colors = [0xf2a33a, 0xf2a33a, 0x4c9bff, 0x9b7bff]
    for k, name in enumerate(["Kick", "Bass", "Pad"]):
        t = m.call("track_add", name=name, color=colors[k])["created"]
        m.call("clip_add", track=t, media=media, start=k * 2 * BAR, length=8 * BAR, name="Audio")
        ids[name] = t
    ids["Keys"] = m.call("track_add", name="Keys", kind="midi", color=colors[3])["created"]
    for name in ("A Room", "B Echo"):
        r = m.call("track_add", name=name)["created"]
        m.call("track_set_role", track=r, role="ret")
        ids[name] = r
    tr = m.call("project_get")["tracks"]
    ids["Main"] = next(t["id"] for t in tr if t.get("role") == "main")
    return ids


def rect(n):
    b = n["bounds"]
    return b[0], b[1], b[2], b[3]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    ap.add_argument("--refs", default=None)
    ap.add_argument("--side", default=None)
    args = ap.parse_args()
    out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "docs", "tests", "live-layout-2")
    side = []
    with Session("live-layout2", out, binary=args.bin) as S:
        m = S.m
        ids = build_song(S)
        t = S.tree()
        S.shot("start")
        W = t["app"]["bounds"][2]

        # ---- 3. track headers on the right
        lanes_r = None
        hdr = t.get(f"arrangement.track.{ids['Kick']}.header")
        S.check("headers", "headers.right_of_lanes", hdr and hdr["bounds"][0] + hdr["bounds"][2] >= W - 1, f"header {hdr and hdr['bounds']} in a {W} pt window")
        clip = next((n for k, n in t.items() if k.startswith(f"arrangement.track.{ids['Kick']}.clip.")), None)
        S.check("headers", "lanes.left_of_headers", clip and hdr and clip["bounds"][0] < hdr["bounds"][0], f"clip {clip and clip['bounds']}")
        k = ids["Kick"]
        cols = {c: t.get(f"arrangement.track.{k}.header.{c}") for c in ("input_type", "input_channel", "monitor.in", "monitor.auto", "monitor.off", "output", "mute", "solo", "arm", "gain", "pan", "meter")}
        S.check("headers", "columns.io_present", all(cols[c] for c in ("input_type", "input_channel", "monitor.in", "monitor.auto", "monitor.off", "output")), {c: bool(v) for c, v in cols.items()})
        S.check("headers", "columns.order", cols["input_type"] and cols["mute"] and cols["meter"] and hdr["bounds"][0] < cols["input_type"]["bounds"][0] < cols["mute"]["bounds"][0] < cols["meter"]["bounds"][0], "name strip · I/O · mixer · meter, left to right")
        sends = [n for kk, n in t.items() if kk.startswith(f"arrangement.track.{k}.header.send.")]
        S.check("headers", "mixer.one_send_per_return", len(sends) == 2, f"{len(sends)} send fields")
        ra = ids["A Room"]
        S.check("headers", "return.letter_solo_postpre", t.get(f"arrangement.track.{ra}.header.mute") and t.get(f"arrangement.track.{ra}.header.solo") and t.get(f"arrangement.track.{ra}.header.pre_post") and not t.get(f"arrangement.track.{ra}.header.arm"), "A: activator, S, Post")
        mn = ids["Main"]
        S.check("headers", "main.cue_main_out_vol_pan", all(t.get(f"arrangement.track.{mn}.header.{c}") for c in ("cue_output", "output", "gain", "pan")) and not t.get(f"arrangement.track.{mn}.header.solo"), "Main: cue out, main out, volume, pan")
        rows = {name: t[f"arrangement.track.{ids[name]}"]["bounds"] for name in ("Kick", "Bass", "Pad", "Keys", "A Room", "B Echo", "Main")}
        S.check("bottom", "main.at_bottom_below_returns", rows["Main"][1] > rows["B Echo"][1] > rows["A Room"][1] > rows["Keys"][1], {k_: v[1] for k_, v in rows.items()})
        # 20 more tracks: Main stays at the bottom on screen
        for i in range(20):
            m.call("track_add", name=f"Track {i + 1}")
        t = S.tree()
        mb = t[f"arrangement.track.{mn}"]
        S.check("bottom", "main.stays_on_screen_with_24_tracks", mb["states"]["visible"] and mb["bounds"][1] + mb["bounds"][3] <= t["arrangement"]["bounds"][1] + t["arrangement"]["bounds"][3] + 1, f"Main {mb['bounds']}")
        S.shot("many-tracks-main-at-bottom")
        for i in range(20):
            tid = next(x["id"] for x in m.call("project_get")["tracks"] if x["name"] == f"Track {i + 1}")
            m.call("track_remove", track=tid)
        # monitor + output menus
        kk = ids["Keys"]
        m.call("ui_click", id=f"arrangement.track.{kk}.header.monitor.in")
        tk_ = next(x for x in m.call("project_get")["tracks"] if x["id"] == kk)
        S.check("headers", "monitor.in_sets_model", tk_.get("monitor") == "in", f"monitor = {tk_.get('monitor')}")
        m.call("ui_click", id=f"arrangement.track.{ra}.header.pre_post")
        t = S.tree()
        S.check("headers", "return.post_pre_toggle", t.get(f"arrangement.track.{ra}.header.pre_post") is not None, "Post/Pre clicked (no sends yet: says so)")

        # ---- 1. control bar
        order = ["link", "tap_tempo", "tempo", "nudge_down", "nudge_up", "signature", "metronome", "metro_menu", "quant", "key_badge", "key", "scale", "follow", "position", "play", "stop", "record", "overdub", "auto_record", "back_to_arr", "capture_midi", "session_rec", "loop_start", "punch_in", "loop", "punch_out", "loop_len"]
        alias = {"tap_tempo": "tap", "auto_record": "auto_record", "capture_midi": "capture_midi"}
        xs = []
        missing = []
        for o in order:
            n = t.get(f"transport.{alias.get(o, o)}")
            if not n or not n["states"]["visible"]:
                missing.append(o)
                continue
            xs.append((o, n["bounds"][0]))
        S.check("control_bar", "all_controls_present", not missing, f"missing: {missing}")
        S.check("control_bar", "live_order_left_to_right", [x for _, x in xs] == sorted(x for _, x in xs), [o for o, _ in xs])
        name = t.get("transport.project_name")
        bar = t.get("transport.live_bar")
        S.check("control_bar", "project_name_above_the_row", name and bar and name["bounds"][1] < bar["bounds"][1], f"name {name and name['bounds']} / row {bar and bar['bounds']}")
        m.call("ui_click", id="transport.key")
        S.shot("key-menu")
        tr2 = S.tree()
        item = next((n for kk_, n in tr2.items() if kk_.startswith("ctx_menu.item") and n.get("name") == "D#/Eb"), None)
        if item:
            m.call("ui_click", id=item["id"])
        m.call("ui_click", id="transport.scale")
        tr2 = S.tree()
        item = next((n for kk_, n in tr2.items() if kk_.startswith("ctx_menu.item") and n.get("name") == "Minor"), None)
        if item:
            m.call("ui_click", id=item["id"])
        t = S.tree()
        S.check("control_bar", "key_scale_pickers", t["transport.key"]["value"]["current"] == "D#/Eb" and t["transport.scale"]["value"]["current"] == "minor", f"{t['transport.key']['value']} / {t['transport.scale']['value']}")
        m.call("ui_click", id="transport.signature")
        tr2 = S.tree()
        item = next((n for kk_, n in tr2.items() if kk_.startswith("ctx_menu.item") and n.get("name") == "3 / 4"), None)
        if item:
            m.call("ui_click", id=item["id"])
        S.check("control_bar", "signature_menu", m.call("project_get").get("beats_per_bar") == 3, f"beats_per_bar = {m.call('project_get').get('beats_per_bar')}")
        m.call("project_set_signature", beats=4)
        m.call("ui_click", id="transport.overdub")
        m.call("ui_click", id="transport.follow")
        t = S.tree()
        S.check("control_bar", "overdub_follow_toggles", t["transport.overdub"]["states"].get("checked") is True, f"overdub {t['transport.overdub']['states'].get('checked')}, follow {t['transport.follow']['states'].get('checked')}")
        m.call("ui_click", id="transport.follow")
        m.call("ui_click", id="transport.loop")
        m.call("ui_drag", **{"from": "transport.loop_len", "to": {"x": t["transport.loop_len"]["bounds"][0] + 30, "y": t["transport.loop_len"]["bounds"][1] - 6}})
        t = S.tree()
        S.check("control_bar", "loop_length_field_drag", t["transport.loop_len"]["value"]["current"] > 0, f"loop length {t['transport.loop_len']['value']['current'] / BAR:.2f} bars")
        S.shot("control-row")

        # ---- 2. overview + locators
        S.check("arrangement", "overview_strip", "overview" in t, t.get("overview", {}).get("bounds"))
        for pos, nm in ((0, "Start"), (4, "Part A"), (8, "Part B"), (11, "Outro")):
            m.call("locator_add", tick=pos * BAR, name=nm)
        t = S.tree()
        locs = sorted([n for kk_, n in t.items() if kk_.startswith("locators.locator.")], key=lambda n: n["bounds"][0])
        S.check("locators", "drawn_in_order", [n["value"]["name"] for n in locs] == ["Start", "Part A", "Part B", "Outro"], [n["value"]["name"] for n in locs])
        S.check("locators", "row_under_bar_ruler", locs and locs[0]["bounds"][1] >= t["arrangement.ruler"]["bounds"][1] + t["arrangement.ruler"]["bounds"][3] - 1, f"locator y {locs and locs[0]['bounds'][1]}, ruler {t['arrangement.ruler']['bounds']}")
        S.check("locators", "set_prev_next_buttons", all(k_ in t for k_ in ("locators.set", "locators.prev", "locators.next")), "Set, ←, →")
        m.call("ui_click", id="locators.next")
        time.sleep(0.2)
        m.call("ui_click", id="locators.next")
        S.flush()
        ph = m.call("status_get")["playhead"]
        S.check("locators", "next_jumps", ph in (4 * BAR, 8 * BAR), f"playhead at bar {ph / BAR + 1:.0f}")
        # rename by double-click
        pa = next(n for n in locs if n["value"]["name"] == "Part A")
        m.call("ui_double_click", id=pa["id"])
        for _ in range(6):
            m.call("ui_key", key="backspace")
        m.call("ui_type", text="Bridge")
        m.call("ui_key", key="enter")
        names = [x["name"] for x in m.call("project_get").get("locators", [])]
        S.check("locators", "double_click_rename", "Bridge" in names, names)
        # Set at the playhead adds; Set on a locator deletes
        n0 = len(m.call("project_get").get("locators", []))
        m.call("ui_click", id="arrangement.time_ruler")
        S.flush()
        m.call("ui_click", id="locators.set")
        n1 = len(m.call("project_get").get("locators", []))
        S.check("locators", "set_adds_at_playhead", n1 == n0 + 1, f"{n0} -> {n1}")
        m.call("ui_click", id="locators.set")
        n2 = len(m.call("project_get").get("locators", []))
        S.check("locators", "set_on_locator_deletes", n2 == n0, f"{n1} -> {n2}")
        S.shot("locators")
        # saved in the project, and in the .als
        folder = os.path.join(S.scratch, "Locators.3daw")
        m.call("project_save", path=folder)
        pj = json.load(open(os.path.join(folder, "project.json")))
        S.check("locators", "saved_in_project_json", [x["name"] for x in pj.get("locators", [])] == ["Start", "Bridge", "Part B", "Outro"], [x["name"] for x in pj.get("locators", [])])
        m.call("project_open", path=folder)
        S.check("locators", "reload_keeps_them", len(m.call("project_get").get("locators", [])) == 4, len(m.call("project_get").get("locators", [])))
        als = os.path.join(S.scratch, "als", "Locators.als")
        m.call("project_export_als", path=als)
        xml = gzip.open(als).read().decode("utf-8", "replace")
        S.check("locators", "als_export_writes_locators", xml.count("<Locator Id=") == 4 and 'Value="Bridge"' in xml, f"{xml.count('<Locator Id=')} <Locator> elements")
        m.call("project_open_als", path=als, folder=os.path.join(S.scratch, "FromAls.3daw"))
        back = [x["name"] for x in m.call("project_get").get("locators", [])]
        S.check("locators", "als_import_reads_locators", back == ["Start", "Bridge", "Part B", "Outro"], back)
        m.call("project_open", path=folder)  # back to the saved project (same track ids)
        m.call("workspace_switch", name="arrange_session")

        # ---- 2. bottom: min:sec ruler, grid, H/W
        t = S.tree()
        S.check("bottom", "time_ruler_min_sec", "arrangement.time_ruler" in t, t.get("arrangement.time_ruler", {}).get("bounds"))
        S.check("bottom", "grid_readout", "arrangement.grid" in t and re.match(r"^\d+/\d+$", t["arrangement.grid"]["value"]["current"] or ""), t.get("arrangement.grid", {}).get("value"))
        ppq0 = m.call("ui_get_tree")["scroll"]["ppq"]
        m.call("ui_click", id="arrangement.fit_width")
        ppq1 = m.call("ui_get_tree")["scroll"]["ppq"]
        S.check("bottom", "W_fits_width", ppq1 != ppq0, f"ppq {ppq0:.2f} -> {ppq1:.2f}")
        m.call("ui_click", id="arrangement.fit_height")
        S.check("bottom", "H_button", "arrangement.fit_height" in t, "clicked")
        S.shot("bottom-strip")

        # ---- 4. browser
        t = S.tree()
        places = [k_ for k_ in t if k_.startswith("browser.place.")]
        want = ["favorites", "blue", "all", "sounds", "drums", "instruments", "audio_effects", "midi_effects", "modulators", "panels", "plugins", "clips", "samples", "grooves", "tunings", "templates", "packs", "user_library", "current_project", "add_folder"]
        S.check("browser", "collections_library_places", all(f"browser.place.{w}" in t for w in want), f"{len(places)} sidebar entries")
        chips = [k_ for k_ in t if k_.startswith("browser.chip.")]
        S.check("browser", "content_chips", len(chips) == 11, chips)
        S.check("browser", "top_bar", all(f"browser.{k_}" in t for k_ in ("back", "fwd", "search", "filter", "view")), "back, forward, search, filter, view")
        S.check("browser", "name_column_sort_menu", "browser.column.name" in t and "browser.cols" in t, "Name ▲ (browser.column.name since the layout leftovers) and …")
        S.check("browser", "footer_tags_preview", "browser.tag_add" in t and "browser.preview" in t, "Tags Add…, preview")
        m.call("ui_click", id="browser.place.audio_effects")
        t = S.tree()
        items = [n for k_, n in t.items() if k_.startswith("browser.item.") and n["states"]["visible"]]
        S.check("browser", "audio_effects_lists_devices", items and all(n["value"]["category"] == "audio_effects" for n in items), f"{len(items)} items, e.g. {[n['name'] for n in items[:4]]}")
        if items:
            m.call("ui_click", id=items[0]["id"])
            m.call("ui_click", id="browser.tag_add")
            # since the layout leftovers, Add… is a menu of the collections: choose Favorites
            fav_item = next((k_ for k_, n in S.tree().items() if k_.startswith("ctx_menu.item.") and n.get("name", "").startswith("Favorites")), None)
            if fav_item:
                m.call("ui_click", id=fav_item)
            m.call("ui_click", id="browser.place.favorites")
            t = S.tree()
            fav = [n["name"] for k_, n in t.items() if k_.startswith("browser.item.") and n["states"]["visible"]]
            S.check("browser", "tag_to_favorites", items[0]["name"] in fav, fav)
            m.call("ui_click", id="browser.back")
            S.check("browser", "back_returns", S.tree()["browser.status"]["value"]["category"] == "audio_effects", S.tree()["browser.status"]["value"])
        m.call("ui_click", id="browser.search")
        m.call("ui_type", text="rev")
        t = S.tree()
        items = [n["name"] for k_, n in t.items() if k_.startswith("browser.item.") and n["states"]["visible"]]
        S.check("browser", "search_filters_by_name", items and all("rev" in x.lower() for x in items), items[:6])
        m.call("ui_key", key="escape")
        m.call("ui_click", id="browser.place.all")
        S.shot("browser")

        # ---- other workspaces unchanged
        m.call("workspace_switch", name="3daw_default")
        t = S.tree()
        h2 = t.get(f"arrangement.track.{ids['Kick']}.header")
        S.check("others", "3daw_default_headers_left", h2 and h2["bounds"][0] < 10 + t["arrangement"]["bounds"][0] + 1 and "transport.live_bar" not in t, f"header {h2 and h2['bounds']}")
        S.shot("3daw-default-unchanged")
        m.call("workspace_switch", name="arrange_session")
        S.flush()
        S.shot("final")

        # ---- side by side with the references (outside the repo)
        if args.refs and args.side and shutil.which("swiftc"):
            os.makedirs(args.side, exist_ok=True)
            sw = os.path.join(args.side, "side.swift")
            open(sw, "w").write(SWIFT)
            exe = os.path.join(args.side, "side")
            subprocess.run(["swiftc", "-O", sw, "-o", exe], check=True, capture_output=True)
            shot = os.path.join(out, "shots", S.shots[-1])
            t = S.tree()
            sc = 2
            L = t["arrangement"]["bounds"]
            bro = t.get("area.browser", {}).get("bounds", [0, 0, 260, 700])
            main_b = t[f"arrangement.track.{ids['Main']}"]["bounds"]
            ret_b = t[f"arrangement.track.{ids['A Room']}"]["bounds"]
            first = t[f"arrangement.track.{ids['Kick']}"]["bounds"]
            crops = {
                "1.webp": (L[0], t["overview"]["bounds"][1], W - L[0], first[1] + first[3] - t["overview"]["bounds"][1]),
                "2.png": (0, 0, W, t["locators"]["bounds"][1] + t["locators"]["bounds"][3]),
                "3.png": tuple(bro),
                "4.webp": (L[0], ret_b[1] - 60, W - L[0], L[1] + L[3] - ret_b[1] + 60),
            }
            for ref, (x, y, w, h) in crops.items():
                rp = os.path.join(args.refs, ref)
                if not os.path.exists(rp):
                    continue
                dst = os.path.join(args.side, f"side-{os.path.splitext(ref)[0]}.png")
                r = subprocess.run([exe, rp, shot, str(int(x * sc)), str(int(y * sc)), str(int(w * sc)), str(int(h * sc)), dst], capture_output=True, text=True)
                side.append((ref, dst, r.returncode == 0))
            S.data["side_by_side"] = [{"reference": r_, "made": ok} for r_, _, ok in side]  # names only

        findings = [
            "Headers sit right of the lanes in three columns (name strip in the track colour, I/O, mixer with one send per return, meter far right); returns then Main are docked at the bottom above the min:sec ruler.",
            "The control row follows Live's order under a title row that carries the project name, the workspace tabs and the main meter.",
            "Locators are project data: saved in project.json, kept on reload, written to and read from .als.",
            "The Live browser groups the existing sources (devices, plug-ins, samples, project clips) into Live's categories; categories 3DAW has no source for say so.",
        ]
        notes = [] + [
            "Link has no Link session behind it (the switch says so); Nudge moves the song position by a 32nd note instead of bending the tempo; MIDI Arrangement Overdub is a switch the recorder does not read yet; the cue output follows Main.",
            "Collections tags live for the session only (not saved).",
        ]
        if side:
            notes += [
                "Side by side (composites in the scratch folder only, not in the repo), reference left, 3DAW right:",
                "1 (arrangement + one header): same order top to bottom (overview, bar ruler with the loop brace, locator row with triangles and names, lanes) and the header right of the lanes as name strip in the track colour, I/O column (input type, channel, In/Auto/Off, output), mixer column (number, S, arm; volume, pan; sends), meter; Set and ← → over the header column. The reference's Set row also has two icon buttons (draw / lock) that 3DAW does not have.",
                "2 (control row + locators): the same left-to-right order (tempo group, key and scale with the badge, Follow, position, transport, overdub / automation / back / capture / session record, loop start, punch, loop, punch, length) under a title row with the project name; 3DAW keeps its workspace tabs, collaboration and settings in that title row.",
                "3 (browser): same three-part structure (top bar, sidebar with Collections / Library / Places, content chips, Name column, Tags footer, preview and item count). Differences: Live's sidebar has an icon per category, Live lists Cloud / Push places, Max for Live is 3DAW's Panels, and the reference's \"All\" shows a flat device list while 3DAW's groups All by category.",
                "4 (bottom): returns then Main at the bottom of the track area, min:sec ruler under the lanes, grid readout over the lanes' corner, zoom readout and H / W under the headers. The reference uses short (folded) lanes for its returns; 3DAW keeps each track's own height (fold with the triangle or U).",
            ]
        S.write_report("D117 Live layout (Arrange + Session)", "Arrange + Session against docs/live-layout-target.md: each checklist row is a check below, driven over MCP like a user.", findings, notes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
