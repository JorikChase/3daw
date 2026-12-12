#!/usr/bin/env python3
"""R27 H3 / D131 user test: the History panel (scripts/usertest_history_panel.py).

Launches its own 3DAW (scratch HOME, `--offscreen --no-audio --no-plugin-scan`: the window is
created but never shown or activated, so nothing comes to the front; screenshots are offscreen
renders over MCP `ui_screenshot`). Drives it over MCP like a user:

  1. edits, a first save (Song): the main branch is named after the file
  2. Save As twice (Song v2, Song v3): each is a branch of the same history
  3. Save a Copy (Song v3 copy): the copy is written as its own project, and is a branch stub
  4. jumps by clicking steps on the timeline; ⌘Z right after a jump jumps back
  5. ⌥⌘Z / ⇧⌥⌘Z (time order across branches), a fork from an older step, a named version,
     switching branches with the chips, the hover tooltip, folding / unfolding actions
  6. quit, reopen the project: every branch, milestone and the current branch come back, and
     the new app session is a milestone; the first file (Song) still opens with its own history

    zig build && python3 scripts/usertest_history_panel.py

Writes docs/tests/history-panel/{report.md, results.json, shots/}.
"""
import base64, json, os, shutil, signal, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usertest_lib  # noqa: E402
from usertest_lib import REPO, Session  # noqa: E402

OUT = os.path.join(REPO, "docs", "tests", "history-panel")


# Session.__enter__ launches through usertest_lib.launch; run every instance offscreen
_orig_launch = usertest_lib.launch


def _launch(binary, home, env_extra=None, args=()):
    return _orig_launch(binary, home, env_extra, ["--offscreen"] + list(args))


usertest_lib.launch = _launch


def crop_shot(S, m, name, node="history"):
    """A screenshot of one UI node (the panel), next to the full-window ones."""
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


def gain_edits(m, n, start=0):
    tid = m.call("project_get")["tracks"][0]["id"]
    for i in range(n):
        m.call("track_set_gain", track=tid, db=-float((start + i) % 24))
        time.sleep(0.02)


def branch_names(g):
    return [b["name"] for b in g["branches"]]


def main():
    work = None
    with Session("history-panel", OUT) as S:
        m = S.m
        # outside the Session's scratch (removed when the first app quits): the reopen needs it
        work = tempfile.mkdtemp(prefix="3daw-ut-history-projects-")
        song = os.path.join(work, "Song.3daw")
        v2 = os.path.join(work, "Song v2.3daw")
        v3 = os.path.join(work, "Song v3.3daw")
        cp = os.path.join(work, "Song v3 copy.3daw")
        t0 = time.time()

        # ---- 1. edits, first save
        m.call("track_add", name="Drums")
        m.call("track_add", name="Bass")
        gain_edits(m, 8)
        m.call("project_save", path=song)
        g = m.call("history_get")
        S.check("1 first save", "main.branch.named", branch_names(g) == ["Song"], branch_names(g))
        S.check("1 first save", "save.milestone", any("save" in x["kinds"] for x in g["milestones"]), [x["kinds"] for x in g["milestones"]])
        r = m.call("history_panel", show=True)
        S.check("1 first save", "panel.shown", r["shown"], r)
        t = tree(m)
        S.check("1 first save", "panel.in.tree", "history" in t and "history.graph" in t, sorted(k for k in t if k.startswith("history"))[:8])
        S.shot("first-save")

        # ---- 2. Save As twice
        gain_edits(m, 6, 8)
        m.call("project_save", path=v2)
        gain_edits(m, 5, 14)
        m.call("project_save", path=v3)
        gain_edits(m, 4, 19)
        g = m.call("history_get")
        S.check("2 save as", "branches", branch_names(g) == ["Song", "Song v2", "Song v3"], branch_names(g))
        S.check("2 save as", "current.is.v3", g["current_name"] == "Song v3", g["current_name"])
        bs = g["branches"]
        S.check("2 save as", "v2.starts.where.song.ends", bs[1]["base"] == bs[0]["tip"], (bs[0], bs[1]))
        S.check("2 save as", "v3.starts.where.v2.ends", bs[2]["base"] == bs[1]["tip"], (bs[1], bs[2]))
        for _ in range(40):  # the backup writer moves the history on its next write
            if os.path.isfile(os.path.join(v3, "history", "nodes.log")):
                break
            time.sleep(0.25)
        S.check("2 save as", "history.moved.with.file", os.path.isfile(os.path.join(v3, "history", "nodes.log")), sorted(os.listdir(v3)))
        S.data["after_save_as"] = {"branches": bs, "steps": g["steps"]}

        # ---- 3. Save a Copy
        m.call("project_save_copy", path=cp)
        g = m.call("history_get")
        cb = next((b for b in g["branches"] if b["name"] == "Song v3 copy"), None)
        S.check("3 save a copy", "copy.branch", cb is not None and cb["kind"] == "copy", cb)
        S.check("3 save a copy", "copy.stub.at.head", cb is not None and cb["tip"] == g["head"] and cb["base"] == g["head"], (cb, g["head"]))
        S.check("3 save a copy", "still.on.v3", g["current_name"] == "Song v3", g["current_name"])
        S.check("3 save a copy", "copy.file.written", os.path.isfile(os.path.join(cp, "project.json")), os.listdir(cp) if os.path.isdir(cp) else "missing")
        S.check("3 save a copy", "copy.has.own.history", os.path.isfile(os.path.join(cp, "history", "nodes.log")), "D132: a complete project with its own history, linked")
        gain_edits(m, 3, 23)
        m.call("ui_click", id="history.fit")
        S.shot("save-as-twice-and-copy")
        crop_shot(S, m, "panel-branches")

        # ---- 4. jump by clicking a step; ⌘Z right after jumps back
        g = m.call("history_get")
        head0 = g["head"]
        gain_before = m.call("project_get")["tracks"][0]["gain_db"]
        song_tip = g["branches"][0]["tip"]
        t = tree(m)
        nid = f"history.node.{song_tip}"
        S.check("4 jump", "milestone.target", nid in t, nid)
        m.call("ui_click", id=nid)
        g = m.call("history_get")
        S.check("4 jump", "click.jumps", g["head"] == song_tip, (g["head"], song_tip))
        S.check("4 jump", "branch.follows", g["current_name"] == "Song", g["current_name"])  # the tip clicked is Song's
        S.shot("jumped-to-song")
        m.call("project_undo")
        g = m.call("history_get")
        S.check("4 jump", "undo.jumps.back", g["head"] == head0 and g["current_name"] == "Song v3", (g["head"], head0, g["current_name"]))
        S.check("4 jump", "state.back", m.call("project_get")["tracks"][0]["gain_db"] == gain_before, gain_before)

        # ---- 5. time travel, fork, name, switch, hover, fold
        m.call("ui_key", key="z", cmd=True, alt=True)
        time.sleep(0.1)
        g = m.call("history_get")
        S.check("5 travel", "alt.cmd.z.back", g["head"] == head0 - 1, (g["head"], head0))
        m.call("ui_key", key="z", cmd=True, alt=True, shift=True)
        time.sleep(0.1)
        g = m.call("history_get")
        S.check("5 travel", "shift.alt.cmd.z.forward", g["head"] == head0, g["head"])
        fork_at = g["branches"][0]["base"] + 6
        tips_before = [b["tip"] for b in g["branches"]]
        g = m.call("history_fork", node=fork_at, name="Idea")
        S.check("5 fork", "fork.current", g["current_name"] == "Idea" and g["head"] == fork_at, (g["current_name"], g["head"]))
        m.call("track_add", name="Keys")
        gain_edits(m, 4, 3)
        g = m.call("history_get")
        idea = next(b for b in g["branches"] if b["name"] == "Idea")
        S.check("5 fork", "fork.grows", idea["tip"] == g["head"] and idea["base"] == fork_at, idea)
        S.check("5 fork", "others.unchanged", [b["tip"] for b in g["branches"][:4]] == tips_before, [b["tip"] for b in g["branches"]])
        g = m.call("history_name", name="Keys idea")
        S.check("5 name", "named.milestone", any(x["name"] == "Keys idea" and "named" in x["kinds"] for x in g["milestones"]), [x for x in g["milestones"] if x["name"]])
        # name another version through the panel: select a step, ✎ Name, type, Return
        tgt = g["branches"][1]["tip"]
        m.call("ui_click", id=f"history.node.{tgt}")
        m.call("ui_click", id="history.name")
        m.call("ui_type", text="v2 rough")
        m.call("ui_key", key="enter")
        time.sleep(0.1)
        g = m.call("history_get")
        S.check("5 name", "named.through.panel", any(x["name"] == "v2 rough" and x["id"] == tgt for x in g["milestones"]), [x for x in g["milestones"] if x["name"]])
        m.call("ui_click", id="history.fit")
        S.shot("fork-and-names")
        crop_shot(S, m, "panel-fork-and-names")
        # chips switch branches
        idx = next(b["index"] for b in g["branches"] if b["name"] == "Song v3")
        m.call("ui_click", id=f"history.branch.{idx}")
        g = m.call("history_get")
        v3b = next(b for b in g["branches"] if b["name"] == "Song v3")
        S.check("5 switch", "chip.switches", g["current_name"] == "Song v3" and g["head"] == v3b["tip"], (g["current_name"], g["head"], v3b["tip"]))
        # hover tooltip
        t = tree(m)
        hov = next((k for k in t if k.startswith("history.node.") and k != f"history.node.{g['head']}"), None)
        if hov:
            m.call("ui_hover", id=hov)
            time.sleep(0.2)
            t = tree(m)
            tip = t.get("history.tip")
            S.check("5 hover", "tooltip", tip is not None and ":" in tip.get("name", ""), tip and tip.get("name"))
            crop_shot(S, m, "hover-tooltip")
        # zoom out until actions fold into "+n", click a pill to unfold
        for _ in range(10):
            m.call("ui_click", id="history.zoom_out")
            if any(k.startswith("history.seg.") for k in tree(m)):
                break
        t = tree(m)
        segs = [k for k in t if k.startswith("history.seg.")]
        S.check("5 fold", "actions.fold", len(segs) > 0, segs[:4])
        crop_shot(S, m, "folded")
        if segs:
            m.call("ui_click", id=segs[0])
            t = tree(m)
            S.check("5 fold", "pill.unfolds", segs[0] not in t, sorted(k for k in t if k.startswith("history.seg."))[:4])
            crop_shot(S, m, "unfolded")
        m.call("ui_click", id="history.fit")
        g_before = m.call("history_get")
        S.data["before_quit"] = {k: g_before[k] for k in ("branches", "marks", "head", "current", "steps")}
        m.call("project_save", path=v3)
        S.data["edit_seconds"] = round(time.time() - t0, 1)

    # ---- 6. reopen in a new app instance: the graph persists
    with Session("history-panel-reopen", os.path.join(OUT, "reopen-tmp"), args=("--project", v3)) as R:
        m = R.m
        g = m.call("history_get")
        bq = S.data["before_quit"]
        R.check("6 reopen", "branches.persist", [b["name"] for b in g["branches"]] == [b["name"] for b in bq["branches"]], [b["name"] for b in g["branches"]])
        R.check("6 reopen", "tips.persist", [b["tip"] for b in g["branches"]] == [b["tip"] for b in bq["branches"]], [b["tip"] for b in g["branches"]])
        R.check("6 reopen", "names.persist", {x["name"] for x in g["marks"] if x["kind"] == "named"} == {"Keys idea", "v2 rough"}, [x for x in g["marks"] if x["kind"] == "named"])
        R.check("6 reopen", "current.persists", g["current_name"] == "Song v3", g["current_name"])
        R.check("6 reopen", "session.milestone", sum(1 for x in g["marks"] if x["kind"] == "session") >= 1, [x["kind"] for x in g["marks"]])
        R.check("6 reopen", "steps.persist", g["steps"] >= bq["steps"], (g["steps"], bq["steps"]))
        m.call("history_panel", show=True)
        m.call("ui_click", id="history.fit")
        R.shot("reopened")
        crop_shot(R, m, "panel-reopened")
        # undo works across the reopen; jump to the fork's tip
        idea = next(b for b in g["branches"] if b["name"] == "Idea")
        g2 = m.call("history_jump", node=idea["tip"])
        R.check("6 reopen", "jump.after.reopen", g2["head"] == idea["tip"] and g2["current_name"] == "Idea", (g2["head"], g2["current_name"]))
        R.check("6 reopen", "fork.state", any(t_["name"] == "Keys" for t_ in m.call("project_get")["tracks"]), [t_["name"] for t_ in m.call("project_get")["tracks"]])
        # the first file still opens with its own history (as it was when it was saved)
        m.call("project_open", path=song)
        g3 = m.call("history_get")
        R.check("6 reopen", "song.own.history", branch_names(g3) == ["Song"], branch_names(g3))
        R.shot("first-file")
    # merge the reopen rows into the main report
    for r in R.rows:
        S.rows.append(r)
    S.shots += [os.path.join("..", "reopen-tmp", "shots", s) for s in R.shots]
    # move reopen shots next to the others
    rs = os.path.join(OUT, "reopen-tmp", "shots")
    for i, s in enumerate(R.shots):
        dst = f"{S.n_shot + i + 1:02d}-{s.split('-', 1)[1]}"
        shutil.move(os.path.join(rs, s), os.path.join(OUT, "shots", dst))
        S.shots[S.shots.index(os.path.join("..", "reopen-tmp", "shots", s))] = dst
    shutil.rmtree(os.path.join(OUT, "reopen-tmp"), ignore_errors=True)
    S.data["reopen_wall_seconds"] = R.data.get("wall_seconds")
    shutil.rmtree(work, ignore_errors=True)
    write(S)


def write(S):
    p, n = S.passed()
    findings = [
        "Save As and Save a Copy are branches of one history: the file you continue in holds every branch; the first file keeps the history it had when it was left.",
        "Click = jump directly (no preview step): ⌘Z right after a jump, a branch switch, a fork or a name undoes that panel action (Photoshop's History rule). Provisional; open with Jorik.",
        "Undo style: ⌘Z = parent on the current line (tree undo, unchanged); ⌥⌘Z / ⇧⌥⌘Z walk every state in time order across branches. Provisional; open with Jorik.",
        "Save a Copy writes a complete project with its own history, linked both ways (D132; superseded the provisional clean copy).",
        "While a project is shared (collab), panel actions are refused; the session keeps its own Loro history (collab DAG unification is open).",
    ]
    S.write_report(
        "History panel (R27 H3 / D131) — user test",
        f"Offscreen 3DAW (`--offscreen --no-audio --no-plugin-scan`, scratch HOME; no window is ever shown), driven over MCP: edits, a first save, Save As twice, Save a Copy, jumps by clicking steps, ⌘Z after a jump, ⌥⌘Z / ⇧⌥⌘Z, a fork, named versions, branch chips, hover, fold/unfold, then quit and reopen. {p}/{n} checks pass.",
        findings,
    )
    # the hand-written part: what was built, the provisional choices, the screenshots
    path = os.path.join(OUT, "report.md")
    rep = open(path).read().replace("against a ReleaseFast build", "against a Debug build (`zig build`)")
    rep = rep.replace(": user test and A/B", "", 1)
    head, _, rest = rep.partition("## Checks")
    shots = "\n".join(f"![{s}](shots/{s})" for s in S.shots)
    open(path, "w").write(head + DESIGN + "\n## Screenshots\n\n" + shots + "\n\n## Checks" + rest)


DESIGN = """## What was built (R27 H3, D131)

**Model** (`src/core/history/meta.zig`, `root.zig`, `graph.zig`). On top of the H1/H2 op DAG:
- *Branches* are named refs to a line through the DAG: `{name, kind (main / save_as / copy / fork), base, tip}`.
  The current branch follows the head: a step recorded on its line moves its tip; an edit after an undo
  moves the branch to the new step and leaves the undone steps as an unnamed side line (nothing is lost);
  an edit from a node no branch reaches starts "Fork n".
- **Save As** (a save to another folder) records a `save_as` milestone and a new branch named after the
  file; the project continues on it, and the history moves with it (the new file holds every branch). The
  file it leaves gets its history flushed first, so it reopens with every step up to the Save As.
  A first save of an Untitled project only names the main branch.
- **Save a Copy** (new: `project_save_copy`, ⇧Space "Save a copy") writes the current state to another folder
  (project + media + plug-in states) and records a `copy` milestone and a branch stub there; the project
  stays where it is. Switching to the stub continues that state inside this project.
- *Milestones*: saves, named versions, Save As / copy points, app sessions (a project reopened), crash
  recoveries; forks (several children), merges (two parents), branch tips/bases and the head are read
  from the DAG. Persisted in `history/refs.bin` (format version 2; version 1 still loads).
- *Panel undo*: ⌘Z right after a jump, a branch switch, a fork, a name or a rename undoes that action
  (Photoshop's History rule); any edit, undo or redo clears it.

**View** (`src/ui/history_ui.zig`): a horizontal timeline, drawn as splines: the main line in the accent,
every branch curving off it in its own colour with its name, unnamed side lines thin and grey; milestones
are large markers (save = disk, named version = yellow with its name, Save As / copy = ringed, session /
recovery = ring with the time, fork / merge = ring, head = white halo); the actions between two milestones
are small dots, folded into a "+n" pill when they would sit closer than 9 pt (a click on the pill zooms
until they unfold; zooming does the same). The time axis is wall-clock time with pauses over 10 min
shortened to a break mark that says how long they were. Hover shows the action and its time. Branch chips
switch (double-click renames). Back / Fwd = ⌥⌘Z / ⇧⌥⌘Z. Fork and Name act on the selected step.
Wheel = scroll in time, ⌥/⌘-wheel = zoom, ⇧-wheel = lanes.

**Placement**: an area editor `history` (D27, dockable / floatable / detachable like any area), closed in
every shipped workspace (Live has no history view: D117/D122). Opened from the workspace menu ("History
⇧⌘H"), ⇧Space "History", ⇧⌘H; it opens as a strip under the main area.

**MCP**: `history_get`, `history_jump`, `history_travel`, `history_branch` (switch / rename),
`history_fork`, `history_name`, `history_panel`, `project_save_copy`; ⌘Z right after a panel action is
`project_undo`. Web: the same panel on the local history (Core.historyNav).

**Tests**: `src/core/history/tests.zig` (H3 cases: jump + ⌘Z back, side lines + ⌥⌘Z, Save As / copy /
fork / name + reopen, refs v1), `graph.zig` (lanes, milestones, segments, breaks), `src/ui/history_test.zig`
(headless panel: closed by default, ⇧⌘H / menu, fold / unfold, click = jump, chips, Fork / Name field,
⌥⌘Z, hover; text goldens in `golden/`, `HISTORY_GOLDEN=1` rewrites).

**`--offscreen`** (new app flag): the window exists for layout, input and MCP screenshots (offscreen
renders) but is never shown, activated or presented to; the app is an accessory (no Dock icon). This run
used it, so no window came to the front.

## Provisional choices (open with Jorik, not decided here)

1. **Click = jump directly**, no preview-then-commit step; the jump is undone by ⌘Z right after it.
2. **Undo style**: ⌘Z / ⇧⌘Z stay tree undo along the current line (parent / last-visited child);
   ⌥⌘Z / ⇧⌥⌘Z step through every state in time order across branches (Vim g- / g+).
3. **Collab**: while a project is shared the panel's actions are refused (the session keeps its own
   Loro history); unifying the two DAGs (R27 §5.6) is open.
4. **History in shared / exported projects**: Save a Copy writes a *clean* copy (no `history/`); Save As
   carries the whole history (every branch) into the new file.
5. Branches are not deleted from the panel yet (GC / retention is H7).

## Full suite

`perl -e 'alarm 2700; exec @ARGV' zig build test --summary all`: 970/986 pass, 15 skipped, **1 fail**:
`io` `als.test.D130: plug-in parameter and on/off automation import …` (expected 3, found 2). It fails the
same way on the base commit `b57e4ba` without this branch (checked in a clean worktree), so it is not
caused by H3. Every history, UI (340, with the 5 History panel tests), app, mcp, appcore and web test passes.

## Known limits

- The panel lists one lane per branch and per unnamed side line, top to bottom in creation order; very
  many undo-then-edit side lines make it tall (⇧-wheel scrolls; lanes get closer, down to 20 pt).
- Milestone names are 48 bytes; node labels are the command name (24 bytes) made readable.
"""


if __name__ == "__main__":
    main()
