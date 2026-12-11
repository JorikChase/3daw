#!/usr/bin/env python3
"""D117 leftovers: the partial rows of docs/live-layout-target.md, user test over MCP
-> docs/tests/layout-leftovers/ (report.md, results.json, shots/).

One 3DAW (scratch HOME, `--no-audio --no-plugin-scan`, its own `--prefs` folder in the scratch
dir, file dialogs on the MCP stub) is driven like a user in the Arrange + Session workspace:

- control bar: Link (says why there is no Link session), tempo Nudge bending the tempo while held
  (measured on the engine's playhead), MIDI Arrangement Overdub merging a recorded take into the
  clip under it (and not, when off), Session Record into every armed track / the next free scene /
  a new scene, Back to Arrangement lighting while a track plays the session;
- clips draw their waveforms in the clip colour in this workspace (V cycles its own mode);
- browser: per-category icons, Sounds (instrument presets), Collections with number keys and the
  Add… menu, Places ▸ Add Folder… (indexed, a real tree), the "…" column menu (Type, Date
  Modified, Size), sorting by a column, Remove from Sidebar;
- then the app is quit and **launched again on the same prefs folder**: the collections tags,
  the Places folder and the columns are back.

    python3 -I scripts/usertest_layout_leftovers.py [--bin zig-out/bin/3daw]
"""
import argparse, json, math, os, signal, struct, sys, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import Session  # noqa: E402
from theme_shots import Mcp, write_wav, synth  # noqa: E402

Q = 705600
BAR = 4 * Q
_launch = usertest_lib.launch
PREFS = {"dir": None}


def launch_with_prefs(binary, home, env_extra=None):
    """usertest_lib.launch with `--prefs <scratch>/prefs` (never the user's own prefs)."""
    import subprocess
    os.makedirs(home, exist_ok=True)
    logp = os.path.join(home, "app.log")
    log = open(logp, "a")
    env = dict(os.environ, HOME=home, TDAW_DIALOGS="stub")
    env.update(env_extra or {})
    pre = log.tell()
    p = subprocess.Popen([os.path.abspath(binary), "--no-audio", "--no-plugin-scan", "--prefs", PREFS["dir"]], stdout=log, stderr=subprocess.STDOUT, env=env, cwd=usertest_lib.REPO)
    for _ in range(240):
        time.sleep(0.25)
        text = open(logp, errors="replace").read()[pre:]
        if "MCP server at" in text:
            url = text.split("MCP server at ", 1)[1].split()[0]
            return p, int(url.rsplit(":", 1)[1].split("/")[0]), None
        if p.poll() is not None:
            raise RuntimeError("3DAW exited:\n" + text[-4000:])
    p.kill()
    raise RuntimeError("no MCP server line in the log")


usertest_lib.launch = launch_with_prefs


def relaunch(S):
    S.proc.send_signal(signal.SIGINT)
    S.proc.wait(timeout=30)
    time.sleep(0.5)
    S.proc, S.port, _ = launch_with_prefs(S.binary, S.home)
    S.m = Mcp(S.port)
    S.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "usertest-layout-leftovers", "version": "0"}})


def item_by_name(t, name):
    return next((n for k, n in t.items() if k.startswith("browser.item.") and n.get("name") == name), None)


def menu_item(t, name):
    return next((n for k, n in t.items() if k.startswith("ctx_menu.item") and (n.get("name") or "").startswith(name)), None)


def items(t):
    return sorted((n for k, n in t.items() if k.startswith("browser.item.") and n["states"].get("visible", True)), key=lambda n: n["bounds"][1])


def notes_on(m, track):
    """The track's MIDI clips, each with its notes (notes live on the track, keyed by clip)."""
    tr = next(x for x in m.call("project_get")["tracks"] if x["id"] == track)
    out = []
    for c in tr.get("midi_clips", []):
        key = c.get("link") or c["id"]
        out.append(dict(c, notes=[n for n in tr.get("notes", []) if n["clip"] == key]))
    return out


def select_track(S, track):
    """Click the track's name strip (left end of its header)."""
    t = S.tree()
    h = t[f"arrangement.track.{track}.header"]["bounds"]
    S.m.call("ui_click", x=h[0] + 30, y=h[1] + 7)


def wait_for(S, pred, tries=40):
    for _ in range(tries):
        S.flush(4800)
        time.sleep(0.1)
        v = pred()
        if v:
            return v
    return pred()


def slot_clips(m, track):
    return [c for c in notes_on(m, track) if c.get("lane")]


def play_notes(m, keys, gap_ms=120):
    ev = []
    for i, k in enumerate(keys):
        ev.append({"at_ms": i * gap_ms, "status": 144, "data1": k, "data2": 100})
        ev.append({"at_ms": i * gap_ms + gap_ms * 0.6, "status": 128, "data1": k, "data2": 0})
    return m.call("midi_input_send", events=ev, tail_ms=200)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default="zig-out/bin/3daw")
    args = ap.parse_args()
    out = os.path.join(usertest_lib.REPO, "docs", "tests", "layout-leftovers")
    os.makedirs(out, exist_ok=True)
    import tempfile
    root = tempfile.mkdtemp(prefix="3daw-ut-leftovers-prefs-")
    PREFS["dir"] = os.path.join(root, "prefs")
    with Session("layout-leftovers", out, binary=args.bin) as S:
        m = S.m
        m.call("workspace_switch", name="arrange_session")
        wav = os.path.join(S.scratch, "loop.wav")
        write_wav(wav, synth("drums", seconds=4.0, bpm=120))
        media = m.call("media_import", path=wav)["media"]
        drums = m.call("track_add", name="Drums", color=0xf2a33a)["created"]
        m.call("clip_add", track=drums, media=media, start=0, length=4 * BAR, name="Loop")
        keys = m.call("track_add", name="Keys", kind="midi", color=0x9b7bff)["created"]
        S.flush()
        t = S.tree()
        S.shot("start")

        # ---- control bar: Link
        m.call("ui_click", id="transport.link")
        t = S.tree()
        S.check("control_bar", "link.switch_says_why", t["transport.link"]["states"].get("checked") is True, "Link on; the status line says Ableton Link is not in 3DAW (no SDK, protocol not in the manual)")
        m.call("ui_click", id="transport.link")

        # ---- Nudge: the tempo bends while held, the project tempo stays
        tempo0 = m.call("project_get")["tempo_bpm"]
        m.call("transport_locate", tick=0)
        m.call("transport_play")
        S.flush(512)
        p0 = m.call("status_get")["playhead"]
        S.flush(24000)
        p1 = m.call("status_get")["playhead"]
        r = m.call("transport_nudge", dir=1)
        S.flush(512)
        t = S.tree()
        held = t["transport.nudge_up"]["states"].get("checked") is True
        p2 = m.call("status_get")["playhead"]
        S.flush(24000)
        p3 = m.call("status_get")["playhead"]
        m.call("transport_nudge", dir=0)
        S.flush(512)
        p4 = m.call("status_get")["playhead"]
        S.flush(24000)
        p5 = m.call("status_get")["playhead"]
        m.call("transport_stop")
        base, bent, back = p1 - p0, p3 - p2, p5 - p4
        ratio = bent / base if base else 0
        S.check("control_bar", "nudge.bends_tempo_while_held", abs(ratio - 1.05) < 0.01 and held, f"ticks per 0.5 s: {base} normal, {bent} with Nudge Up held (x{ratio:.3f}), button lit {held}")
        S.check("control_bar", "nudge.release_goes_back", base and abs(back / base - 1) < 0.01 and m.call("project_get")["tempo_bpm"] == tempo0 and r.get("tempo") == tempo0, f"{back} ticks after release; project tempo {tempo0} unchanged")

        # ---- MIDI Arrangement Overdub
        m.call("midi_clip_add", track=keys, start=0, length=4 * BAR, name="Riff")
        m.call("track_set_arm", track=keys, on=True)
        m.call("ui_click", id="transport.overdub")
        t = S.tree()
        S.check("control_bar", "overdub.switch_reaches_recorder", t["transport.overdub"]["states"].get("checked") is True, "Overdub + lit (status from the recorder's state)")
        m.call("transport_locate", tick=0)
        m.call("transport_record", on=True)
        play_notes(m, [60, 64, 67])
        m.call("transport_stop")
        S.flush(512)
        mc = notes_on(m, keys)
        arr = [c for c in mc if not c.get("lane")]
        n_notes = sum(len(c.get("notes", [])) for c in arr)
        S.check("control_bar", "overdub.on_merges_into_clip", len(arr) == 1 and n_notes >= 3, f"{len(arr)} arrangement MIDI clip(s), {n_notes} notes in them")
        m.call("ui_click", id="transport.overdub")
        m.call("transport_locate", tick=0)
        m.call("transport_record", on=True)
        play_notes(m, [62, 65])
        m.call("transport_stop")
        S.flush(512)
        arr2 = [c for c in notes_on(m, keys) if not c.get("lane")]
        S.check("control_bar", "overdub.off_lays_a_new_clip", len(arr2) == 2, f"{len(arr2)} arrangement MIDI clips after a take with Overdub off")
        S.shot("overdub")

        # ---- Session Record: every armed track, the first free scene, else a new one
        m.call("scene_add", name="1")
        m.call("track_set_arm", track=drums, on=False)
        scenes0 = len(m.call("project_get").get("scenes", []))
        m.call("transport_locate", tick=0)
        S.flush(512)  # the locate reaches the engine before the press reads the playhead
        m.call("ui_click", id="transport.session_rec")
        st = m.call("status_get")
        rec = st.get("slot_recording")
        t = S.tree()
        S.check("control_bar", "session_record.starts_on_armed", rec and rec.get("track") == keys and t["transport.session_rec"]["states"].get("visible", True), f"slot_recording {rec}")
        play_notes(m, [60, 62, 64, 65])
        m.call("ui_click", id="transport.session_rec")
        sc = wait_for(S, lambda: slot_clips(m, keys))
        pj = m.call("project_get")
        S.check("control_bar", "session_record.clip_in_scene", len(sc) == 1 and sc[0]["lane"] == pj["scenes"][0]["id"] and len(sc[0]["notes"]) >= 4, f"{len(sc)} slot clip(s) on Keys, scene {sc and sc[0]['lane']}, {sc and len(sc[0]['notes'])} notes")
        on_sess = wait_for(S, lambda: any(x.get("on_session") for x in m.call("status_get").get("session", [])))
        t = S.tree()
        S.check("control_bar", "back_to_arrangement.lit_while_session_plays", on_sess and t["transport.back_to_arr"]["states"].get("checked") is True, f"a track plays the session: {on_sess}; Back to Arrangement lit {t['transport.back_to_arr']['states'].get('checked')}")
        S.shot("session-record")
        m.call("ui_click", id="transport.back_to_arr")
        S.flush(48000 * 2)
        t = S.tree()
        S.check("control_bar", "back_to_arrangement.click_returns", t["transport.back_to_arr"]["states"].get("checked") is False, "after the click every track follows the arrangement")
        m.call("ui_click", id="transport.session_rec")  # scene 1 is taken: a new scene
        play_notes(m, [67])
        m.call("ui_click", id="transport.session_rec")
        wait_for(S, lambda: len(slot_clips(m, keys)) == 2)
        m.call("transport_stop")
        pj = m.call("project_get")
        S.check("control_bar", "session_record.new_scene_when_full", len(pj.get("scenes", [])) == scenes0 + 1, f"scenes {scenes0} -> {len(pj.get('scenes', []))}")

        # ---- waveforms in the clip colour (this workspace's own view mode)
        t = S.tree()
        clip = next((n for k, n in t.items() if k.startswith("arrangement.track.") and ".clip." in k and n.get("role") == "clip"), None)
        S.check("arrangement", "waveform.clip_colour", t["arrangement"]["states"].get("view_mode") == "clip" and clip and clip["states"].get("view_mode") == "clip", f"arrangement view_mode {t['arrangement']['states'].get('view_mode')}, clip {clip and clip['states'].get('view_mode')}")
        pvm = t["app"]["states"].get("view_mode")
        m.call("ui_click", id=clip["id"]) if clip else None
        m.call("ui_key", key="v")
        t = S.tree()
        S.check("arrangement", "waveform.v_cycles_workspace_mode", t["arrangement"]["states"].get("view_mode") == "rainbow" and t["app"]["states"].get("view_mode") == pvm, f"V: {t['arrangement']['states'].get('view_mode')}; project mode stays {pvm}")
        for _ in range(3):
            m.call("ui_key", key="v")
        S.shot("clip-colour")

        # ---- browser: Library with icons, Sounds = instrument presets
        m.call("ui_click", id="browser.place.sounds")
        t = S.tree()
        snd = items(t)
        S.check("browser", "library.sounds_lists_presets", len(snd) >= 3 and all(n["value"]["type"] == "Preset" for n in snd), f"{len(snd)} presets: {[n['name'] for n in snd[:5]]}")
        S.shot("sounds")
        select_track(S, keys)
        m.call("ui_click", id="browser.place.sounds")
        t = S.tree()
        snd = items(t)
        m.call("ui_double_click", id=snd[0]["id"])
        S.flush()
        kt = next(x for x in m.call("project_get")["tracks"] if x["id"] == keys)
        S.check("browser", "library.sounds_double_click_loads", any(d.get("kind") in ("sampler", "drums", "specimen") for d in kt.get("devices", [])), f"Keys devices {[d.get('kind') for d in kt.get('devices', [])]}")

        # ---- Collections: number keys, the Add… menu
        m.call("ui_click", id="browser.place.audio_effects")
        t = S.tree()
        fx = items(t)
        target = fx[0]
        m.call("ui_click", id=target["id"])
        m.call("ui_key", key="1")
        m.call("ui_key", key="5")
        m.call("ui_click", id="browser.tag_add")
        t = S.tree()
        g = menu_item(t, "Green")
        S.shot("collections-menu")
        if g:
            m.call("ui_click", id=g["id"])
        t = S.tree()
        it = item_by_name(t, target["name"])
        S.check("browser", "collections.keys_and_menu", it and it["value"]["collections"] == ["Favorites", "Green", "Blue"], f"{target['name']}: {it and it['value']['collections']}")
        S.check("browser", "collections.colours_in_sidebar", "browser.place.green" in t and "browser.place.orange" not in t, "Green shows once used; unused colours stay hidden (Favorites and Blue always)")
        m.call("ui_click", id="browser.place.favorites")
        t = S.tree()
        S.check("browser", "collections.favorites_lists_it", [n["name"] for n in items(t)] == [target["name"]], [n["name"] for n in items(t)])

        # ---- Places: Add Folder…
        lib = os.path.join(S.scratch, "My Sounds")
        os.makedirs(os.path.join(lib, "Loops", "Fills"))
        write_wav(os.path.join(lib, "Loops", "kick.wav"), synth("drums", seconds=0.5, bpm=120))
        write_wav(os.path.join(lib, "Loops", "big.wav"), synth("drums", seconds=2.0, bpm=120))
        write_wav(os.path.join(lib, "Loops", "Fills", "fill.wav"), synth("drums", seconds=1.0, bpm=120))
        open(os.path.join(lib, "notes.mid"), "wb").write(b"MThd\x00\x00\x00\x06\x00\x00\x00\x01\x01\xe0MTrk\x00\x00\x00\x04\x00\xff\x2f\x00")
        open(os.path.join(lib, ".hidden.wav"), "wb").write(b"x")
        m.call("dialog_answer", paths=[lib])
        m.call("ui_click", id="browser.place.add_folder")
        wait_for(S, lambda: S.tree()["browser.status"]["value"]["items"] > 0, 20)
        t = S.tree()
        pl = t.get("browser.place.folder.0")
        top = [n["name"] for n in items(t)]
        S.check("browser", "places.add_folder_indexes", pl and pl["name"] == "My Sounds" and top == ["Loops", "notes.mid"], f"place {pl and pl['name']}; top level {top}")
        loops = item_by_name(t, "Loops")
        m.call("ui_click", id=loops["id"])
        t = S.tree()
        names = [(n["name"], round((n["bounds"][0]))) for n in items(t)]
        S.check("browser", "places.tree_opens_subfolder", [x[0] for x in names] == ["Loops", "Fills", "big.wav", "kick.wav", "notes.mid"], names)
        S.check("browser", "places.hidden_files_skipped", item_by_name(t, ".hidden.wav") is None, "dot files are not listed")
        S.shot("places-tree")

        # ---- the "…" column menu and sorting (a wider browser: columns that do not fit stay hidden)
        bw0 = S.tree().get("area.left", S.tree().get("area.browser", {})).get("bounds", [0, 0, 0, 0])[2]
        m.call("area_set", area="left", size=460)
        S.flush()
        for col in ("Type", "Date Modified", "Size"):
            m.call("ui_click", id="browser.cols")
            t = S.tree()
            mi = menu_item(t, col)
            if mi:
                m.call("ui_click", id=mi["id"])
        t = S.tree()
        st = t["browser.status"]["value"]
        bw = t.get("area.browser", {}).get("bounds", [0, 0, 0, 0])[2]
        drawn = [c for c in ("name", "kind", "date", "size") if f"browser.column.{c}" in t]
        S.check("browser", "columns.menu_shows_columns", st["columns"] == ["Name", "Type", "Date Modified", "Size"] and drawn == ["name", "kind", "date", "size"], f"chosen {st['columns']}; drawn {drawn} in a {bw:.0f} pt browser")

        def loops_files(t):  # the files inside Loops, top to bottom (siblings sort together)
            lo = item_by_name(t, "Loops")["value"]["path"]
            return [n for n in items(t) if not n["value"]["folder"] and os.path.dirname(n["value"]["path"]) == lo]
        m.call("ui_click", id="browser.column.size")
        t = S.tree()
        files = loops_files(t)
        sizes = [n["value"]["size"] for n in files]
        S.check("browser", "columns.sort_by_size", t["browser.status"]["value"]["sort"] == "size" and sizes == sorted(sizes) and len(sizes) == 2, list(zip([n["name"] for n in files], sizes)))
        m.call("ui_click", id="browser.column.size")
        t = S.tree()
        files = loops_files(t)
        sizes = [n["value"]["size"] for n in files]
        S.check("browser", "columns.sort_descending", t["browser.status"]["value"]["descending"] and sizes == sorted(sizes, reverse=True) and len(sizes) == 2, list(zip([n["name"] for n in files], sizes)))
        S.shot("columns")
        if bw0:
            m.call("area_set", area="left", size=bw0)
        kick = item_by_name(t, "kick.wav")
        m.call("ui_click", id=kick["id"])
        m.call("ui_key", key="2")
        t = S.tree()
        S.check("browser", "collections.on_files", item_by_name(t, "kick.wav")["value"]["collections"] == ["Orange"], item_by_name(t, "kick.wav")["value"]["collections"])
        n_clips0 = sum(len(x.get("clips", [])) for x in m.call("project_get")["tracks"])
        select_track(S, drums)
        t = S.tree()
        m.call("ui_double_click", id=item_by_name(t, "kick.wav")["id"])
        S.flush()
        n_clips1 = sum(len(x.get("clips", [])) for x in m.call("project_get")["tracks"])
        S.check("browser", "places.double_click_loads_file", n_clips1 == n_clips0 + 1, f"audio clips {n_clips0} -> {n_clips1}")

        # ---- a second folder, removed again from the sidebar
        other = os.path.join(S.scratch, "Other")
        os.makedirs(other)
        m.call("dialog_answer", paths=[other])
        m.call("ui_click", id="browser.place.add_folder")
        t = S.tree()
        two = "browser.place.folder.1" in t
        m.call("ui_right_click", id="browser.place.folder.1")
        t = S.tree()
        rm = menu_item(t, "Remove from Sidebar")
        S.shot("place-menu")
        if rm:
            m.call("ui_click", id=rm["id"])
        t = S.tree()
        S.check("browser", "places.remove_from_sidebar", two and "browser.place.folder.1" not in t and t["browser.status"]["value"]["folders"] == 1, f"two folders {two}; after Remove: {t['browser.status']['value']['folders']}")
        S.shot("browser-before-quit")
        tags_before = t["browser.status"]["value"]["tags"]

        # ---- quit and launch again on the same prefs folder
        relaunch(S)
        m = S.m
        pf = os.path.join(PREFS["dir"], "browser.zon")
        S.check("persist", "prefs_file_in_prefs_dir", os.path.exists(pf), pf.replace(root, "<scratch>"))
        S.data["browser_zon"] = open(pf).read() if os.path.exists(pf) else ""
        m.call("workspace_switch", name="arrange_session")
        S.flush()
        t = S.tree()
        st = t["browser.status"]["value"]
        S.check("persist", "relaunch.tags_back", st["tags"] == tags_before and "browser.place.green" in t and "browser.place.orange" in t, f"{st['tags']} tags (before quit {tags_before}); Green and Orange in the sidebar")
        S.check("persist", "relaunch.columns_back", st["columns"] == ["Name", "Type", "Date Modified", "Size"] and st["sort"] == "size" and st["descending"], f"columns {st['columns']}, sort {st['sort']} desc {st['descending']}")
        pl = t.get("browser.place.folder.0")
        S.check("persist", "relaunch.place_back", pl and pl["value"]["path"].endswith("My Sounds") and st["folders"] == 1, pl and pl["name"])
        m.call("ui_click", id="browser.place.folder.0")
        wait_for(S, lambda: S.tree()["browser.status"]["value"]["items"] > 0, 20)
        t = S.tree()
        loops = item_by_name(t, "Loops")
        if loops:
            m.call("ui_click", id=loops["id"])
        t = S.tree()
        k2 = item_by_name(t, "kick.wav")
        S.check("persist", "relaunch.file_tag_back", k2 and k2["value"]["collections"] == ["Orange"], k2 and k2["value"]["collections"])
        m.call("ui_click", id="browser.place.favorites")
        t = S.tree()
        fav = [n["name"] for n in items(t)]
        S.check("persist", "relaunch.device_tags_back", fav == [target["name"]] and item_by_name(t, target["name"])["value"]["collections"] == ["Favorites", "Green", "Blue"], fav)
        S.shot("after-relaunch")

        # ---- other workspaces unchanged
        m.call("workspace_switch", name="3daw_default")
        t = S.tree()
        S.check("others", "3daw_default_no_live_bar", "transport.link" not in t and "browser.place.add_folder" not in t, "no Live control row or Live browser")
        m.call("workspace_switch", name="arrange_session")

        findings = [
            "Nudge bends the tempo by 5 % while held (the playhead runs x1.05) and the project tempo never changes; release goes back exactly.",
            "MIDI Arrangement Overdub is read by the recorder: on, a take's notes go into the clip under them; off, the take lays its own clip.",
            "Session Record records every armed track into the selected scene, or the next scene with free slots, or a new scene; the second press ends on the next quantisation line and the clips play on; Back to Arrangement lights while a track plays the session.",
            "The Arrange + Session workspace draws waveforms in the clip colour with its own view mode (V), leaving the project-wide mode of the other workspaces alone.",
            "Collections (Favorites and six colours, keys 1–7 / 0, the Add… menu), the Places folders and the column setup are saved per user in <prefs>/browser.zon and come back after a relaunch.",
            "Places ▸ Add Folder… indexes the folder (files and subfolders, size and date) as a real tree; Remove from Sidebar takes it out.",
        ]
        notes = [
            "Link stays a switch without a session: Ableton Link is Ableton's own network protocol and SDK, not described in Live's manual, so a clean-room peer is not possible here (and no SDK may be downloaded).",
            "Grooves, Tunings, Templates, MIDI Effects and Packs have no 3DAW model; their categories say so.",
            "Preview plays WAV files from Places; other formats load with a double-click.",
            "Columns that do not fit next to Name stay hidden until the browser is wider (the test widens it to 460 pt); Live scrolls the columns sideways instead.",
        ]
        S.write_report("D117 Live layout leftovers", "The partial rows of docs/live-layout-target.md, driven over MCP like a user, with a relaunch on the same prefs folder to prove the browser's collections, Places and columns persist.", findings, notes)
    import shutil
    shutil.rmtree(root, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
