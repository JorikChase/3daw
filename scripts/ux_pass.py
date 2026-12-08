#!/usr/bin/env python3
"""UX interactivity pass (docs/ux-audit/README.md): drives a running 3DAW over MCP and pokes every
interactive node in `ui_get_tree`, recording what happened. Opt-in, stdlib only.

    zig build -Doptimize=ReleaseSafe
    ./zig-out/bin/3daw --no-audio --no-plugin-scan --port 7599 &
    python3 scripts/ux_pass.py --url http://127.0.0.1:7599/mcp \
        --als "$HOME/Desktop/sound/fhgj Project/shard.als" --out docs/ux-audit/pass

Per node (sampled: --per-kind nodes of each id pattern, digits folded to N; --all for every one):
  click / double-click / drag it through the OS input queue (ui_click / ui_drag), then check
  - alive       the app still answers (no crash, no hang)
  - id_stable   the node still exists under the same id (unless the action removes it)
  - hovered     the tree marks the node hovered with the pointer on it (D57)
  - cursor      the cursor the tree reports matches the node's role (D57)
  - edit/undo   if the project revision moved: project_undo restores the project exactly
  - dead        nothing changed at all (no revision, no tree change, no state) = dead control
Then Tab walks keyboard focus (D57) and records the focus order.
Writes <out>.json (every result) and <out>.md (summary table). Exit 1 on crash or undo mismatch.
"""
import argparse, base64, json, re, sys, time, urllib.request

SKIP = re.compile(r"^(transport\.(record|share)|dialog\.share\.start|presence\.|transport\.status)")
# actions that legitimately take their node away (remove buttons, closing a dialog, fold)
REMOVES = re.compile(r"(remove|\.close$|\.cancel$|dialog\.|palette\.item)")
CURSOR = {  # role -> acceptable cursors after the pointer lands on the node
    "button": {"pointing_hand"}, "toggle": {"pointing_hand"}, "tab": {"pointing_hand"},
    "slider": {"pointing_hand"}, "knob": {"pointing_hand"}, "menuitem": {"pointing_hand"},
    "clip": {"open_hand", "closed_hand"}, "handle": {"resize_ew", "open_hand", "closed_hand", "resize_ns"},
    "separator": {"resize_ew", "resize_ns"},
}


class Mcp:
    def __init__(self, url):
        self.url, self.n = url, 0
        self.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "ux-pass", "version": "1"}})

    def rpc(self, method, params=None, timeout=60):
        self.n += 1
        body = json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params or {}}).encode()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
        r = json.loads(urllib.request.urlopen(req, timeout=timeout).read())
        if "error" in r:
            raise RuntimeError(r["error"])
        return r["result"]

    def call(self, name, **args):
        r = self.rpc("tools/call", {"name": name, "arguments": args})
        if r.get("isError"):
            raise RuntimeError(f"{name}: {r['content'][0].get('text', '')}")
        if "structuredContent" in r:
            return r["structuredContent"]
        c = r["content"][0]
        return json.loads(c["text"]) if c.get("type") == "text" else c

    def tree(self):
        return self.call("ui_get_tree")

    def project(self):
        p = self.call("project_get")
        p.pop("revision", None)
        return p

    def shot(self, path):
        r = self.rpc("tools/call", {"name": "ui_screenshot", "arguments": {}})
        open(path, "wb").write(base64.b64decode(r["content"][0]["data"]))


def pattern(i):
    return re.sub(r"\.\d+", ".N", i)


def canon(t):
    """The tree without hover/press/focus and the pointer: what an action really changed."""
    hv = ("hovered", "pressed", "focused")
    return (t.get("layout"), t.get("scroll"), [(n["id"], n.get("bounds"), n.get("value"), {k: v for k, v in n["states"].items() if k not in hv}) for n in t["nodes"]])


def tree_opened(t0, t1):
    """A dialog or the palette appeared (it covers the node, so no hover is right)."""
    ids0 = {n["id"] for n in t0["nodes"]}
    return any(n["id"] not in ids0 and (n["id"].startswith("dialog.") or n["id"] == "palette") for n in t1["nodes"])


def centre(n):
    x, y, w, h = n["bounds"]
    return x + w / 2, y + h / 2


def settle(m, s=0.08):
    time.sleep(s)


def poke(m, n):
    """One interaction on node n; returns the action name."""
    acts = n.get("actions") or []
    nid = n["id"]
    x, y = centre(n)
    if n.get("role") in ("slider", "knob") or ("drag" in acts and "click" not in acts):
        if n.get("role") == "separator":
            dx, dy = (0, -12) if n["bounds"][2] > n["bounds"][3] else (-12, 0)
        elif n.get("role") == "knob":
            dx, dy = 0, -16
        else:
            dx, dy = 16, 0
        m.call("ui_drag", **{"from": {"id": nid}, "to": {"x": x + dx, "y": y + dy}, "steps": 4})
        return "drag"
    if "click" in acts:
        m.call("ui_click", id=nid)
        return "click"
    if "double_click" in acts:
        m.call("ui_double_click", id=nid)
        return "double_click"
    return "none"


def reset(m):
    for _ in range(2):
        m.call("ui_key", key="escape")
    settle(m, 0.05)


def run(args):
    m = Mcp(args.url)
    if args.als:
        m.call("project_open_als", path=args.als, folder=args.folder)
        for _ in range(300):
            if not m.call("status_get").get("job"):
                break
            time.sleep(0.5)
    t = m.tree()
    if args.select_track:
        m.call("ui_click", id=f"arrangement.track.{args.select_track}.header")
        t = m.tree()
    nodes = [n for n in t["nodes"] if n["states"].get("visible") and n.get("actions") and not SKIP.search(n["id"])]
    by_pat = {}
    for n in nodes:
        by_pat.setdefault(pattern(n["id"]), []).append(n)
    todo = [n for p, ns in sorted(by_pat.items()) for n in (ns if args.all else ns[: args.per_kind])]
    print(f"[ux-pass] {len(nodes)} interactive nodes in {len(by_pat)} patterns; poking {len(todo)}", file=sys.stderr)
    results = []
    for n in todo:
        nid = n["id"]
        r = {"id": nid, "pattern": pattern(nid), "role": n.get("role"), "w": n["bounds"][2], "h": n["bounds"][3]}
        try:
            p0 = m.project()
            t0 = m.tree()
            cur = next((x for x in t0["nodes"] if x["id"] == nid), None)
            if cur is None or not cur["states"].get("visible"):
                r["skipped"] = "not visible any more"
                results.append(r)
                continue
            r["action"] = poke(m, cur)
            settle(m)
            t1 = m.tree()
            r["alive"] = True
            after = next((x for x in t1["nodes"] if x["id"] == nid), None)
            r["id_stable"] = after is not None or bool(REMOVES.search(nid))
            # hover and cursor are judged after a click only (a drag leaves the pointer elsewhere),
            # and only when the node did not move (a click that inserts rows moves it away)
            still = after is not None and r["action"] == "click" and after["bounds"] == cur["bounds"] and not tree_opened(t0, t1)
            if still:
                r["hovered"] = bool(after["states"].get("hovered"))
            ptr = t1.get("pointer")
            if still and ptr and r["role"] in CURSOR:
                r["cursor"] = ptr["cursor"]
                r["cursor_ok"] = ptr["cursor"] in CURSOR[r["role"]]
            p1 = m.project()
            edited = p1 != p0
            r["edited"] = edited
            tree_changed = canon(t0) != canon(t1)
            strip = lambda s: {k: v for k, v in s.items() if k not in ("hovered", "pressed", "focused")}
            states_changed = after is not None and strip(cur["states"]) != strip(after["states"]) or (after is not None and cur.get("value") != after.get("value"))
            r["dead"] = not (edited or tree_changed or states_changed)
            if edited:
                undo_steps = 0
                while m.project() != p0 and undo_steps < 4:
                    m.call("project_undo")
                    undo_steps += 1
                    settle(m, 0.05)
                r["undo_steps"] = undo_steps
                r["undo_ok"] = m.project() == p0
            reset(m)
        except Exception as e:  # noqa: BLE001 - record and go on, unless the app is gone
            r["error"] = str(e)[:300]
            try:
                m.call("status_get")
                r["alive"] = True
            except Exception:  # noqa: BLE001
                r["alive"] = False
                results.append(r)
                break
        results.append(r)
    # keyboard focus walk (D57): Tab N times
    focus = []
    try:
        reset(m)
        for _ in range(args.tabs):
            m.call("ui_key", key="tab")
            settle(m, 0.03)
            f = [x for x in m.tree()["nodes"] if x["states"].get("focused")]
            focus.append(f[0]["id"] if f else None)
        reset(m)
    except Exception as e:  # noqa: BLE001
        focus.append(f"error: {e}")
    return results, focus


def report(results, focus, out):
    json.dump({"results": results, "focus_order": focus}, open(out + ".json", "w"), indent=1)
    bad = lambda r: (r.get("error") or not r.get("alive", True) or r.get("id_stable") is False or r.get("undo_ok") is False
                     or r.get("dead") or r.get("hovered") is False or r.get("cursor_ok") is False)
    lines = ["# UX pass results", "", f"{len(results)} nodes poked; focus walk visited {len(set(f for f in focus if f))} distinct nodes in {len(focus)} Tab presses.", ""]
    agg = {}
    for r in results:
        a = agg.setdefault(r["pattern"], {"n": 0, "dead": 0, "no_hover": 0, "cursor": set(), "bad_cursor": 0, "undo_bad": 0, "err": 0, "edited": 0, "small": 0})
        a["n"] += 1
        a["dead"] += bool(r.get("dead"))
        a["no_hover"] += r.get("hovered") is False
        a["bad_cursor"] += r.get("cursor_ok") is False
        if r.get("cursor"):
            a["cursor"].add(r["cursor"])
        a["undo_bad"] += r.get("undo_ok") is False
        a["edited"] += bool(r.get("edited"))
        a["err"] += bool(r.get("error"))
        a["small"] += min(r["w"], r["h"]) < 16
    lines += ["| pattern | n | edited | dead | no hover | cursor | bad cursor | undo fails | errors | < 16 pt |", "|---|---|---|---|---|---|---|---|---|---|"]
    for p, a in sorted(agg.items()):
        lines.append(f"| `{p}` | {a['n']} | {a['edited']} | {a['dead'] or ''} | {a['no_hover'] or ''} | {', '.join(sorted(a['cursor']))} | {a['bad_cursor'] or ''} | {a['undo_bad'] or ''} | {a['err'] or ''} | {a['small'] or ''} |")
    lines += ["", "## Problems", ""]
    for r in results:
        if bad(r):
            lines.append(f"- `{r['id']}` ({r.get('role')}, {r.get('action')}): " + ", ".join(
                k for k in ("dead", "error") if r.get(k)) + (" no-hover" if r.get("hovered") is False else "") +
                (f" cursor={r.get('cursor')}" if r.get("cursor_ok") is False else "") +
                (" undo-mismatch" if r.get("undo_ok") is False else "") + (" id-gone" if r.get("id_stable") is False else "") +
                (f" — {r['error']}" if r.get("error") else ""))
    lines += ["", "## Focus order (first Tab presses)", "", ", ".join(f"`{f}`" for f in focus[:40])]
    open(out + ".md", "w").write("\n".join(lines) + "\n")
    crashed = any(not r.get("alive", True) for r in results)
    return 1 if crashed or any(r.get("undo_ok") is False for r in results) else 0


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default="http://127.0.0.1:7480/mcp")
    ap.add_argument("--als", help="open this Live set first")
    ap.add_argument("--folder", help="project folder for --als")
    ap.add_argument("--select-track", type=int, help="click this track's header first (shows its devices)")
    ap.add_argument("--per-kind", type=int, default=2)
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--tabs", type=int, default=40)
    ap.add_argument("--out", default="ux-pass")
    a = ap.parse_args()
    res, foc = run(a)
    sys.exit(report(res, foc, a.out))
