#!/usr/bin/env python3
"""3DAW end-to-end MCP regression suite (docs/testing/e2e.md).

    zig build e2e                                   # build, then run every case
    zig build e2e -- --only palette,session         # a subset
    python3 -I tests/e2e/run.py --exe zig-out/bin/3daw --out /tmp/e2e [--port 7480] [--update-goldens]

Launches the real app (windowed: screenshots need the GPU and a GUI session) with an isolated
HOME / prefs / TMPDIR under the run folder, drives it over MCP, and writes
<out>/report.json + <out>/report.md (+ screenshots, diffs and renders under <out>/artifacts).
Exit code 0 = every case passed. Standard library only.
"""
import argparse, datetime, importlib, json, os, pkgutil, subprocess, sys, tempfile, time, traceback

sys.dont_write_bytecode = True  # never leave __pycache__ in tests/
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import harness as H  # noqa: E402
import cases  # noqa: E402
from cases import REGISTRY, Ctx  # noqa: E402


def load_cases():
    for mod in pkgutil.iter_modules(cases.__path__):
        if not mod.name.startswith("_") and mod.name != "common":
            importlib.import_module(f"cases.{mod.name}")
    return sorted(REGISTRY, key=lambda c: c["order"])


def git(*a):
    try:
        return subprocess.run(["git", *a], cwd=H.repo_root(), capture_output=True, text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return "?"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--exe", default=os.path.join(H.repo_root(), "zig-out", "bin", "3daw"))
    ap.add_argument("--out", default=None, help="report folder (default zig-out/e2e/<timestamp>)")
    ap.add_argument("--port", type=int, default=0, help="MCP port (default: a free one; 7480 is the app default)")
    ap.add_argument("--only", default="", help="comma-separated case names or tags")
    ap.add_argument("--skip", default="", help="comma-separated case names or tags")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--update-goldens", action="store_true", help="rewrite tests/e2e/goldens from this run")
    ap.add_argument("--no-audio", action="store_true", help="start the app with --no-audio: playback cases are skipped (the transport does not run without an audio device)")
    ap.add_argument("--size", default="1440x900")
    ap.add_argument("--keep", action="store_true", help="keep the temp run folder (HOME, prefs, projects, media); default: deleted at the end")
    ap.add_argument("--cap-scale", type=float, default=1.0, help="multiply every time cap (slow machines, Debug builds)")
    a = ap.parse_args()

    all_cases = load_cases()
    if a.list:
        for c in all_cases:
            print(f"{c['name']:<22} cap {c['cap']:>4.0f} s  tags {','.join(c['tags'])}  {c['doc']}")
        return 0
    only = {x for x in a.only.split(",") if x}
    skip = {x for x in a.skip.split(",") if x}
    if not only:
        skip.add("selftest")  # harness self-test runs only when asked for
    sel = [c for c in all_cases if (not only or c["name"] in only or only & set(c["tags"])) and not (c["name"] in skip or skip & set(c["tags"]))]
    if not sel:
        print("no cases selected", file=sys.stderr)
        return 2
    if not os.path.exists(a.exe):
        print(f"no app at {a.exe}: run `zig build` first", file=sys.stderr)
        return 2

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    out = os.path.abspath(a.out or os.path.join(H.repo_root(), "zig-out", "e2e", stamp))
    os.makedirs(out, exist_ok=True)
    # The app's own files (HOME, prefs, projects, media) live in a short temp path: macOS
    # socket/path limits and spaces in the repo path stay out of the way.
    root = tempfile.mkdtemp(prefix="3daw-e2e-")
    port = a.port or H.free_port()
    run = H.Run(out)
    app = H.App(a.exe, root, port, size=a.size, audio=not a.no_audio)
    ctx = Ctx(run=run, app=app, root=root, out=out, update_goldens=a.update_goldens, cap_scale=a.cap_scale)
    print(f"3DAW e2e: {len(sel)} case(s), app {a.exe}, port {port}\n  run folder {root}\n  report     {out}/report.md", flush=True)
    meta = {"build": a.exe, "commit": git("rev-parse", "--short", "HEAD"), "dirty": bool(git("status", "--porcelain", "--untracked-files=no")),
            "started": stamp, "port": port, "size": a.size, "audio": not a.no_audio, "selected": [c["name"] for c in sel]}
    t_all = time.monotonic()
    try:
        for c in sel:
            run_case(ctx, c)
    finally:
        app.kill()
        if not a.keep:
            import shutil
            shutil.rmtree(root, ignore_errors=True)  # ~20 MB per run otherwise left in TMPDIR
        meta["launches"] = app.launches
        meta["seconds"] = round(time.monotonic() - t_all, 1)
        rep = run.write_report(meta)
    s = rep["summary"]
    print(f"\n{s['passed']}/{s['cases']} cases passed, {s['skipped']} skipped ({s['checks'] - s['failed_checks']}/{s['checks']} checks) in {meta['seconds']} s; app launched {app.launches}x")
    print(f"report: {out}/report.md")
    return 0 if s["failed"] == 0 else 1  # skipped cases do not fail the run


def run_case(ctx, c):
    run, app = ctx.run, ctx.app
    rec = {"name": c["name"], "doc": c["doc"], "status": "pass", "checks": [], "failed_checks": 0, "steps": [], "artifacts": [], "seconds": 0.0, "error": None, "launch": None}
    run.cases.append(rec)
    run.case = rec
    print(f"\n▶ {c['name']} — {c['doc']}", flush=True)
    t0 = time.monotonic()
    cap = c["cap"] * ctx.cap_scale
    try:
        with run.step("setup", cap=90 * ctx.cap_scale):
            ctx.ensure_app()
            rec["launch"] = app.launches
            ctx.fresh_project(c)
        with run.step(c["name"], cap=cap):
            c["fn"](ctx)
    except H.Skip as e:
        rec["status"], rec["error"] = "skipped", str(e)
    except H.CheckFailed as e:
        rec["status"], rec["error"] = "fail", str(e)
    except H.StepTimeout as e:
        rec["status"], rec["error"] = "timeout", str(e)
        app.kill()  # hung or too slow: the next case starts from a fresh process
    except H.AppDied as e:
        rec["status"], rec["error"] = "app died", f"{e}\n{app.log_tail()}"
        app.kill()
    except Exception as e:  # noqa: BLE001 - a broken case must not stop the suite
        rec["status"], rec["error"] = "error", f"{type(e).__name__}: {e}\n{traceback.format_exc(limit=4)}"
        if not app.alive():
            rec["status"] = "app died"
            rec["error"] += "\n" + app.log_tail()
    finally:
        # The process may have died without a failing call (crash after the last check).
        if rec["status"] == "pass" and not app.alive():
            rec["status"], rec["error"] = "app died", "3daw exited during the case\n" + app.log_tail()
    if rec["status"] == "pass" and rec["failed_checks"]:
        rec["status"] = "fail"
    rec["seconds"] = round(time.monotonic() - t0, 2)
    print(f"  {'✔' if rec['status'] == 'pass' else '–' if rec['status'] == 'skipped' else '✘'} {c['name']}: {rec['status']} in {rec['seconds']:.1f} s" + (f" — {rec['error'].splitlines()[0]}" if rec["error"] else ""), flush=True)


if __name__ == "__main__":
    sys.exit(main())
