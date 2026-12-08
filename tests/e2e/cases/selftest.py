"""Harness self-test (opt-in: `--only selftest`): restart after a crash, step caps."""
import os, signal, time

import harness as H
from cases import case


@case("selftest_harness", cap=120, tags=("selftest",), order=99)
def selftest_harness(ctx):
    """The harness relaunches a killed app and cuts off a step that runs past its cap"""
    app = ctx.app
    with ctx.step("SIGKILL the app, then ensure_app relaunches", cap=90):
        n = app.launches
        os.killpg(app.proc.pid, signal.SIGKILL)
        app.proc.wait(timeout=5)
        try:
            ctx.m.rpc("tools/call", {"name": "status_get", "arguments": {}}, timeout=3)
            ctx.check(False, "a call to a dead app raises AppDied")
        except H.AppDied:
            ctx.check(True, "a call to a dead app raises AppDied")
        ctx.ensure_app()
        ctx.check(app.launches == n + 1 and app.alive(), "relaunched once", app.launches)
        ctx.check(ctx.m.call("status_get").get("playing") is False, "the new process answers")
    try:
        with ctx.step("a step over its cap", cap=1):
            time.sleep(1.2)
            ctx.m.call("status_get")
        ctx.check(False, "a call after the cap raises StepTimeout")
    except H.StepTimeout:
        ctx.check(True, "a call after the cap raises StepTimeout")
