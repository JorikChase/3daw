#!/usr/bin/env python3
"""R27 H4 user test: compare, A/B, merge with known conflicts, cherry-pick (scripts/usertest_history_merge.py).

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window is created
but never shown or activated; screenshots are offscreen renders over MCP `ui_screenshot`). Nothing is
ever played: the A/B renders are offline only (history_ab render), and `play` is never called.

  1. a project (Bass + Drums, a "Verse" clip): the base; the main line changes Bass gain −6 dB and the
     clip gain −3 dB, and adds a clip on Drums
  2. a branch "Idea" from the base: Bass gain −2 dB and clip gain −9 dB (two known conflicts), Drums
     renamed "Perc", the clip moved, an EQ on Drums, a clip on Drums (the same entity id as main's)
  3. Compare (the panel: B chosen with the "B" button and a click, then Compare): the counts, the mini
     arrangement, the list of changes; A/B rendered offline (both the same length, they differ)
  4. Merge "Idea": dry run lists exactly the 2 conflicts; in the panel "Theirs" for the clip gain,
     "Mine" for the track gain, Apply: one step, a two-parent node; ⌘Z (project_undo) restores the
     state before, redo brings it back
  5. Cherry-pick from a third branch "Alt": one action (an EQ), then a segment (rename + tempo); undo each
  6. Save: the merge and pick survive in the saved history (history_get after save)

    zig build && python3 scripts/usertest_history_merge.py

Writes docs/tests/history-merge/{report.md, results.json, shots/}.
"""
import base64, json, math, os, struct, subprocess, sys, tempfile, time, wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import REPO, Session  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "history-merge")
Q = 705600  # ticks per quarter

_orig_launch = usertest_lib.launch


def _launch(binary, home, env_extra=None, args=()):
    return _orig_launch(binary, home, env_extra, ["--offscreen"] + list(args))


usertest_lib.launch = _launch


def tone(path, hz, seconds=2.0, amp=0.25, rate=48000):
    n = int(seconds * rate)
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        fr = bytearray()
        for i in range(n):
            v = int(amp * 32767 * math.sin(2 * math.pi * hz * i / rate))
            fr += struct.pack("<hh", v, v)
        w.writeframes(bytes(fr))


def crop_shot(S, m, name, node="history"):
    S.n_shot += 1
    time.sleep(0.25)
    fn = f"{S.n_shot:02d}-{name}.png"
    path = os.path.join(S.out, "shots", fn)
    try:
        img = m.call("ui_screenshot", id=node)
        with open(path, "wb") as f:
            f.write(base64.b64decode(img["data"]))
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", path, "--out", path], capture_output=True)
        S.shots.append(fn)
    except Exception as e:
        S.check("shots", f"shot.{name}", False, e)


def tree(m):
    return {n["id"]: n for n in m.call("ui_get_tree")["nodes"]}


def val(node):
    v = node.get("value")
    if isinstance(v, str):
        try:
            return json.loads(v)
        except Exception:
            return v
    return v


def track(p, tid):
    return next(t for t in p["tracks"] if t["id"] == tid)


def canon(p):
    """The parts of project_get this test changes (stable across undo / redo)."""
    out = {"bpm": p.get("bpm") or p.get("tempo"), "tracks": []}
    for t in p["tracks"]:
        out["tracks"].append({
            "id": t["id"], "name": t["name"], "gain": round(t.get("gain_db", 0), 3),
            "devices": [d.get("kind") for d in t.get("devices", [])],
            "clips": sorted((c["id"], c.get("name"), c.get("start"), round(c.get("gain_db", 0), 3)) for c in t.get("clips", [])),
        })
    return out


def head(m):
    return m.call("history_get")["head"]


def main():
    with Session("history-merge", OUT) as S:
        m = S.m
        sc = tempfile.mkdtemp(prefix="3daw-ut-history-merge-")
        a_wav, b_wav = os.path.join(sc, "a220.wav"), os.path.join(sc, "b330.wav")
        tone(a_wav, 220)
        tone(b_wav, 330)
        m.call("history_panel", show=True)

        # ---- 1. the base and the main line
        bass = m.call("track_add", name="Bass")["created"]
        drums = m.call("track_add", name="Drums")["created"]
        ma = m.call("media_import", path=a_wav)["media"]
        mb = m.call("media_import", path=b_wav)["media"]
        verse = m.call("clip_add", track=bass, media=ma, start=0, length=4 * Q, name="Verse")["created"]
        base = head(m)
        m.call("track_set_gain", track=bass, db=-6.0)
        m.call("clip_set_gain", clip=verse, db=-3.0)
        main_hit = m.call("clip_add", track=drums, media=mb, start=0, length=2 * Q, name="Main hit")["created"]
        main_tip = head(m)
        S.check("setup", "main.line", main_tip > base, f"base {base}, main tip {main_tip}")

        # ---- 2. the branch "Idea" from the base
        m.call("history_fork", node=base, name="Idea")
        m.call("track_set_gain", track=bass, db=-2.0)
        m.call("track_rename", track=drums, name="Perc")
        m.call("clip_set_gain", clip=verse, db=-9.0)
        m.call("clip_move", clip=verse, track=bass, start=4 * Q)
        idea_hit = m.call("clip_add", track=drums, media=mb, start=4 * Q, length=2 * Q, name="Idea hit")["created"]
        m.call("device_add", track=drums, kind="eq")
        idea_tip = head(m)
        g = m.call("history_get")
        names = [b["name"] for b in g["branches"]]
        S.check("setup", "idea.branch", "Idea" in names, f"branches {names}; Idea tip {idea_tip}")
        S.check("setup", "same.entity.id", idea_hit == main_hit, f"main's clip {main_hit} and Idea's clip {idea_hit}: the same id (both branches count from the fork point)")
        m.call("history_branch", branch="0")
        S.check("setup", "back.on.main", head(m) == main_tip, f"head {head(m)}")
        before_merge = canon(m.call("project_get"))
        crop_shot(S, m, "two-branches")

        # ---- 3. compare in the panel: "B", a click on Idea's tip, Compare
        m.call("ui_click", id="history.fit")
        m.call("ui_click", id="history.set_b")
        m.call("ui_click", id=f"history.node.{idea_tip}")
        t = tree(m)
        S.check("compare", "b.chosen.no.jump", head(m) == main_tip and "history.compare" in t and not (t["history.compare"].get("states") or {}).get("disabled", False),
                f"head stays {head(m)}; Compare enabled")
        m.call("ui_click", id="history.compare")
        t = tree(m)
        cv = val(t.get("history.compare_view", {})) or {}
        S.check("compare", "panel.view", "history.mini" in t and cv.get("total", 0) > 0, f"compare view {cv}")
        d = m.call("history_compare", a=main_tip, b=idea_tip)
        c = d["counts"]
        S.check("compare", "counts", c.get("clip", {}).get("changed") == 1 and c.get("clip", {}).get("added") == 1 and c.get("clip", {}).get("removed") == 1
                and c.get("device", {}).get("added") == 1 and c.get("track", {}).get("changed") == 2,
                f"counts {c}: Verse changed; Main hit (A only) removed and Idea hit (B only) added although both have id {main_hit}")
        verse_item = next((i for i in d["items"] if "Verse" in i["label"]), None)
        S.check("compare", "verse.detail", verse_item is not None and "gain db -3 → -9" in verse_item["detail"] and f"start 0 → {4 * Q}" in verse_item["detail"],
                verse_item and verse_item["detail"])
        rows = {r["name"]: r for r in d["rows"]}
        S.check("compare", "mini.rows", "Bass" in rows and ("Perc" in rows) and rows["Perc"]["devices"] >= 1, f"rows {[(r['name'], r['change'], r['devices']) for r in d['rows']]}")
        moved = [b for b in d["boxes"] if b["change"] == "changed" and b["a"][0] != b["b"][0]]
        S.check("compare", "mini.boxes", len(d["boxes"]) >= 2 and len(moved) >= 1, f"{len(d['boxes'])} clip boxes, {len(moved)} moved")
        S.data["compare"] = d
        crop_shot(S, m, "compare")

        # A/B: offline renders only (nothing is played)
        ab = m.call("history_ab", op="render", a=main_tip, b=idea_tip, out_dir=os.path.join(sc, "ab"))
        same_len = os.path.getsize(os.path.join(sc, "ab", "A.wav")) == os.path.getsize(os.path.join(sc, "ab", "B.wav"))
        S.check("ab", "rendered", ab["ready"] and ab["frames"] > 0 and same_len, f"{ab['seconds']:.2f} s each, render {ab['render_ms']:.0f} ms, A.wav/B.wav same size: {same_len}")
        S.check("ab", "differ", ab["diff_peak_db"] > -60 and ab["rms_db"][0] > -60 and ab["rms_db"][1] > -60,
                f"RMS A {ab['rms_db'][0]:.1f} dB, B {ab['rms_db'][1]:.1f} dB, peak |A−B| {ab['diff_peak_db']:.1f} dB")
        m.call("ui_click", id="history.ab.b")
        ab2 = m.call("history_ab", op="state")
        S.check("ab", "switch.b", ab2["which"] == "B" and not ab2["playing"], f"which {ab2['which']}, playing {ab2['playing']} (never played)")
        m.call("history_ab", op="select", which=0)
        S.check("ab", "switch.a", m.call("history_ab", op="state")["which"] == "A", "A again")
        same = m.call("history_ab", op="render", a=main_tip, b=main_tip)
        S.check("ab", "identical.when.same", same["diff_peak_db"] <= -149, f"A vs A: peak diff {same['diff_peak_db']} dB")
        m.call("history_ab", op="render", a=main_tip, b=idea_tip)
        S.data["ab"] = ab
        crop_shot(S, m, "compare-ab-rendered")

        # ---- 4. merge "Idea": known conflicts
        pl = m.call("history_merge", branch="Idea", dry_run=True)
        labels = [x["label"] for x in pl["conflicts"]]
        S.check("merge", "plan.two.conflicts", len(pl["conflicts"]) == 2
                and any("Verse" in x and "gain db" in x for x in labels) and any('Track "Bass"' in x and "gain db" in x for x in labels),
                f"{labels}")
        cg = next(x for x in pl["conflicts"] if "Verse" in x["label"])
        tg = next(x for x in pl["conflicts"] if 'Track "Bass"' in x["label"])
        S.check("merge", "plan.values", (cg["mine"], cg["theirs"], cg["base"]) == ("-3", "-9", "0") and (tg["mine"], tg["theirs"]) == ("-6", "-2"),
                f"clip gain mine {cg['mine']} / theirs {cg['theirs']} (base {cg['base']}); track gain mine {tg['mine']} / theirs {tg['theirs']}")
        S.check("merge", "plan.auto", pl["auto"] > 0 and pl["renumbered"] >= 1 and pl["base"] == base,
                f"{pl['auto']} automatic changes, {pl['renumbered']} entities renumbered, base {pl['base']}; {pl['auto_changes'][:6]}")
        S.data["merge_plan"] = pl
        t = tree(m)
        pv = val(t.get("history.plan", {})) or {}
        S.check("merge", "panel.plan", pv.get("conflicts") == 2 and "history.conflict.theirs.0" in t, f"panel plan {pv}")
        # Theirs for the clip gain, Mine for the track gain (in the panel)
        ci = cg["index"]
        m.call("ui_click", id=f"history.conflict.theirs.{ci}")
        crop_shot(S, m, "merge-plan")
        undo0 = m.call("history_get")["undo_steps"]
        m.call("ui_click", id="history.plan.apply")
        time.sleep(0.2)
        p = m.call("project_get")
        g = m.call("history_get", all=True)
        mnode = g["head"]
        node = next(n for n in g["nodes"] if n["id"] == mnode)
        ms = next((x for x in g["milestones"] if x["id"] == mnode), {})
        S.check("merge", "applied.state", track(p, drums)["name"] == "Perc" and round(track(p, bass)["gain_db"], 2) == -6.0
                and any(c_["name"] == "Verse" and round(c_["gain_db"], 2) == -9.0 and c_["start"] == 4 * Q for c_ in track(p, bass)["clips"])
                and len(track(p, drums).get("devices", [])) == 1,
                f"Drums → {track(p, drums)['name']}, Bass gain {track(p, bass)['gain_db']} (mine), Verse gain −9 (theirs) at bar 2, EQ on Drums")
        hits = [c_ for c_ in track(p, drums)["clips"]]
        S.check("merge", "both.new.clips", sorted(c_["name"] for c_ in hits) == ["Idea hit", "Main hit"] and len({c_["id"] for c_ in hits}) == 2,
                f"Drums clips {[(c_['id'], c_['name']) for c_ in hits]}")
        S.check("merge", "one.step.two.parents", g["undo_steps"] == undo0 + 1 and node["parent"] == main_tip and "merge" in ms.get("kinds", []),
                f"undo steps {undo0} → {g['undo_steps']}; node {mnode} parent {node['parent']}, milestone kinds {ms.get('kinds')}")
        after_merge = canon(p)
        crop_shot(S, m, "merged")
        m.call("project_undo")
        S.check("merge", "undo.restores", canon(m.call("project_get")) == before_merge and head(m) == main_tip, f"head {head(m)}")
        m.call("project_redo")
        S.check("merge", "redo.reapplies", canon(m.call("project_get")) == after_merge and head(m) == mnode, f"head {head(m)}")
        again = None
        try:
            m.call("history_merge", branch="Idea", dry_run=True)
        except Exception as e:
            again = str(e)
        S.check("merge", "already.merged", again is not None and "AlreadyMerged" in again, again)

        # ---- 5. cherry-pick from "Alt"
        merged_tip = head(m)
        m.call("history_fork", node=base, name="Alt")
        alt0 = head(m)
        m.call("track_rename", track=bass, name="Sub")
        m.call("project_set_tempo", bpm=128.0)
        seg_end = head(m)
        m.call("device_add", track=bass, kind="eq")
        alt_eq = head(m)
        m.call("history_branch", branch="0")
        S.check("pick", "on.main", head(m) == merged_tip, f"head {head(m)}")
        before_pick = canon(m.call("project_get"))
        # one action, through the panel: B = the EQ step, Pick, Apply
        m.call("ui_click", id="history.fit")
        m.call("ui_click", id="history.set_b")
        m.call("ui_click", id=f"history.node.{alt_eq}")
        m.call("ui_click", id="history.pick")
        t = tree(m)
        pv = val(t.get("history.plan", {})) or {}
        S.check("pick", "panel.plan", pv.get("mode") == "pick" and pv.get("conflicts") == 0, f"{pv}")
        crop_shot(S, m, "pick-plan")
        m.call("ui_click", id="history.plan.apply")
        p = m.call("project_get")
        S.check("pick", "one.action", track(p, bass)["name"] == "Bass" and len(track(p, bass).get("devices", [])) == 1 and head(m) != merged_tip,
                f"Bass devices {[d_.get('kind') for d_ in track(p, bass).get('devices', [])]}, name unchanged")
        m.call("project_undo")
        S.check("pick", "undo.action", canon(m.call("project_get")) == before_pick, f"head {head(m)}")
        # a segment over MCP: rename + tempo
        r = m.call("history_pick", node=seg_end, **{"from": alt0})
        p = m.call("project_get")
        S.check("pick", "segment", track(p, bass)["name"] == "Sub" and len(track(p, bass).get("devices", [])) == 0 and r["plan"]["conflicts"] == [],
                f"Bass → {track(p, bass)['name']}, tempo picked too; {r['plan']['auto']} changes")
        m.call("project_undo")
        S.check("pick", "undo.segment", canon(m.call("project_get")) == before_pick, "")
        m.call("ui_click", id="history.fit")
        crop_shot(S, m, "graph-after")

        # ---- 6. save: the merge is part of the saved history
        song = os.path.join(sc, "Song.3daw")
        m.call("project_save", path=song)
        g = m.call("history_get", all=True)
        hdir = os.path.join(song, "history")
        for _ in range(40):  # the backup worker writes it shortly after the save
            if os.path.isfile(os.path.join(hdir, "nodes.log")):
                break
            time.sleep(0.25)
        S.check("save", "merge.kept", any(n["id"] == mnode for n in g["nodes"]) and os.path.isfile(os.path.join(hdir, "nodes.log")),
                f"{g['nodes_total']} nodes; history/ in the saved folder: {sorted(os.listdir(hdir)) if os.path.isdir(hdir) else 'missing'}")
        S.shot("window")
    write(S)


def write(S):
    p, n = S.passed()
    findings = [
        "Merge is three-way at field level from the deepest common ancestor (following both parents of earlier merges, so merging a branch twice starts from what was merged).",
        "Two branches count entity ids from the same fork point, so both can create a different clip 'N'; the merge renumbers the incoming branch's new entities past the current branch's ids (and every id field / order list pointing at them).",
        "Default for a conflict is Mine (R27 §5.4); Theirs per item, or All theirs.",
        "A/B renders run offline on the UI thread (fast for songs of seconds to a few minutes; a worker is a follow-up). Playback is the engine's preview voice through the normal output, only on Play; this test never plays.",
        "Known limit: entities brought over by a merge were renumbered, so a later merge of the same branch sees edits to them as an entity conflict (mine kept by default).",
    ]
    S.write_report(
        "History compare / merge / cherry-pick (R27 H4)",
        f"Offscreen 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME; no window is ever shown, nothing is played), driven over MCP and panel clicks: two branches with two known conflicts and an id collision, Compare with A/B renders, Merge with per-conflict choices, ⌘Z / redo, cherry-pick of one action and of a segment, save. {p}/{n} checks pass.",
        findings,
    )
    path = os.path.join(OUT, "report.md")
    rep = open(path).read().replace("against a ReleaseFast build", "against a Debug build (`zig build`)")
    rep = rep.replace(": user test and A/B", "", 1)
    head_, _, rest = rep.partition("## Checks")
    shots = "\n".join(f"![{s}](shots/{s})" for s in S.shots)
    open(path, "w").write(head_ + DESIGN + "\n## Screenshots\n\n" + shots + "\n\n## Checks" + rest)


DESIGN = """## What was built (R27 H4)

**Core** (`src/core/history/merge.zig`, History methods in `root.zig`, `Tree.recordApplied`):
- *Documents of nodes*: any node's collab-schema document is rebuilt from its nearest checkpoint plus
  forward ops (`docAt`), without moving the head.
- *Compare* (`History.compare`): the two documents entity by entity: tracks, clips, devices, automation,
  contents (notes, warp markers, gain points …), project settings, each added / removed / changed with the
  fields that changed (before → after); track rows (B's order, then A's removed tracks) and clip boxes in A
  and in B for the mini arrangement; order changes.
- *Merge* (`mergePlan` + `applyPlan`): base = the deepest common ancestor (both parents of merges count).
  For every entity and field: only theirs changed → taken automatically; both changed to different values →
  a **conflict** (field). An entity removed on one side and edited on the other → one conflict for the
  entity. Order lists: when one side only added members, the other's order is kept with the new members
  inserted after their predecessor; both reordered → a conflict. The result is recorded as **one node with
  two parents** (the head and the merged node) and one undo step; the live Project is brought along by the
  incremental rebuild (only touched tracks).
- *Ids*: when both sides created entities since the base, theirs' new ids are renumbered past ours
  (`id_keys`: track, clip, lane, link, sidechain, owner … and ParamAddr owners, map names, order lists).
- *Cherry-pick* (`pickPlan`): the same three-way rule with base = the state before the picked action (its
  parent) or before a segment (the milestone before it); an ordinary node, one undo step.

**Panel** (`src/ui/history_ui.zig`): "B" then a click (or ⌥/⇧-click) chooses the second step without
jumping (A = the selected step or the head; both get A / B tags). **Compare** opens a pane under the
timeline: title with counts, the mini arrangement (clips added green, removed as red outlines where they
were, changed yellow with a dim ghost where they were; badges D / A / N for devices, automation, contents
per track) and the list of changes; **Render A/B** renders both offline, then **A / B** switch (while
playing, at the same position) and **Play / Stop** play through the normal output. **Merge** and **Pick** open the
plan: what applies automatically, the conflicts with **Mine / Theirs** per item, All mine / All theirs,
Apply (one step) / Cancel.

**MCP**: `history_compare`, `history_merge` (dry_run, theirs, all_theirs), `history_pick` (node, from),
`history_ab` (render / select / play / stop / state; out_dir writes A.wav / B.wav).

**Tests**: `src/core/history/merge_test.zig` (compare; merge auto + conflicts + ours default + undo / redo +
two parents; theirs per conflict and entity remove-vs-edit; id renumbering, order lists, merging twice;
cherry-pick one action / segment / conflicts / undo; persist round trip), `src/ui/history_test.zig` (panel:
B, Compare, Merge with Mine / Theirs, Pick, ⌘Z; goldens `compare`, `merge-plan`).
"""


if __name__ == "__main__":
    main()
