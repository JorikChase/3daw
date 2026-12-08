"""Smoke: the app answers, the tree has the schema, and a tool error comes back as an error."""
import harness as H
from cases import case
from cases import common as C


@case("smoke", cap=30, tags=("core",), order=1)
def smoke(ctx):
    """App starts, MCP answers, UI tree + project are sane"""
    m = ctx.m
    t = ctx.tree()
    ctx.require(t.get("schema") == "3daw.ui-tree/1", "ui tree schema 3daw.ui-tree/1", t.get("schema"))
    ctx.check(H.find(t, "transport.play") is not None, "transport.play in the tree")
    ids = [n["id"] for n in H.nodes(t)]
    ctx.check(len(ids) == len(set(ids)), "node ids unique", len(ids))
    st = m.call("status_get")
    ctx.check(st.get("playing") is False, "transport stopped on a fresh project", st)
    d = C.demo_song(ctx, bars=2)
    p = C.project(ctx)
    user = [t for t in p.get("tracks", []) if t.get("role") != "main"]
    ctx.check(len(user) == 2 and all(len(t["clips"]) == 1 for t in user), "demo song: 2 tracks with 1 clip each (+ Main)", [(t["name"], len(t["clips"])) for t in user])
    ok, err = m.try_call("ui_click", id="no.such.node")
    ctx.check(not ok, "unknown node id is a tool error", err)
