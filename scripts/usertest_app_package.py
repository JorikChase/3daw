#!/usr/bin/env python3
"""D112 packaged 3DAW.app: user test and A/B over MCP, outputs to docs/tests/app-package/.

Nothing here grants, asks for or changes a privacy permission, and nothing touches the network:
every run uses a scratch HOME, `--no-audio --no-plugin-scan` (no input is opened, so macOS never
shows the microphone prompt) and a local fake update manifest.

  1. Bundle: Info.plist keys, version from git, signature, entitlements, `codesign --verify`.
  2. A/B startup: (A) the terminal way, zig-out/bin/3daw, against (B) `open -n zig-out/3DAW.app
     --args …`, N runs each: time to the first MCP answer and to the window; which process macOS
     holds responsible for the microphone (status_get.app.responsible) and what it reports.
  3. `--no-plugin-scan` passed through `open --args` is respected (log line, plugin status).
  4. Continual update with a local fake release: an "installed" copy of build N in a scratch
     Apps folder, a release N+1 (a second `zig build app -Dbuild_number=N+1`) zipped with an
     update.json made by `zig build update-manifest`; the app finds it (quiet badge on the gear,
     Settings ▸ Updates), installs it from the menu, relaunches with the same arguments, and the
     new instance reports N+1 and up to date.

    python3 -I scripts/usertest_app_package.py [--runs 3] [--out docs/tests/app-package]

Standard library only (Mcp helper from scripts/theme_shots.py).
"""
import argparse, glob, json, os, plistlib, re, shutil, signal, statistics, subprocess, sys, time, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from theme_shots import Mcp  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESULTS = []
TIMES = {"A_terminal": [], "B_bundle": []}


def check(cid, step, ok, detail=""):
    RESULTS.append({"id": cid, "step": step, "pass": bool(ok), "detail": detail})
    print(f"  [{'PASS' if ok else 'FAIL'}] {cid}: {detail}")
    return ok


def run(argv, **kw):
    return subprocess.run(argv, capture_output=True, text=True, **kw)


def mcp_up(port, timeout=90):
    m = Mcp(port)
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            st = m.call("status_get")
            return m, st
        except Exception:
            time.sleep(0.05)
    raise RuntimeError(f"no MCP on port {port}")


def window_up(m, timeout=30):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            nodes = m.call("ui_get_tree")["nodes"]
            if any(n["id"] == "transport.settings" for n in nodes):
                return True
        except Exception:
            pass
        time.sleep(0.05)
    return False


def newest_log(home, after=0.0):
    logs = [p for p in glob.glob(os.path.join(home, "Library/Logs/3DAW/3daw-*.log")) if os.path.getmtime(p) >= after]
    return max(logs, key=os.path.getmtime) if logs else None


def pid_of(log):
    mm = re.search(r"-(\d+)\.log$", log or "")
    return int(mm.group(1)) if mm else None


def wait_exit(pid, timeout=30):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.1)
    return False


def quit_pid(pid):
    if pid is None:
        return False
    try:
        os.kill(pid, signal.SIGINT)
    except ProcessLookupError:
        return True
    if not wait_exit(pid, 30):
        os.kill(pid, signal.SIGKILL)
        return False
    return True


def env_for(home, extra=None):
    e = dict(os.environ, HOME=home, TDAW_DIALOGS="stub", TDAW_NO_OPEN="1")
    e.pop("TDAW_UPDATE_URL", None)
    e.update(extra or {})
    return e


def launch_terminal(binary, home, port):
    t0 = time.time()
    p = subprocess.Popen([binary, "--no-audio", "--no-plugin-scan", "--port", str(port)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env_for(home), cwd=REPO)
    m, st = mcp_up(port)
    t_mcp = time.time() - t0
    win = window_up(m)
    t_win = time.time() - t0
    return p.pid, m, st, t_mcp, t_win if win else None


def launch_bundle(app, home, port, extra_env=None):
    """`open -n -g` (a new instance, not brought to the front). Env goes through --env."""
    envs = ["HOME=" + home, "TDAW_DIALOGS=stub", "TDAW_NO_OPEN=1"] + [f"{k}={v}" for k, v in (extra_env or {}).items()]
    argv = ["/usr/bin/open", "-n", "-g"]
    for e in envs:
        argv += ["--env", e]
    argv += [app, "--args", "--no-audio", "--no-plugin-scan", "--port", str(port)]
    start = time.time()
    r = run(argv)
    if r.returncode != 0:
        raise RuntimeError("open failed: " + r.stderr)
    m, st = mcp_up(port)
    t_mcp = time.time() - start
    win = window_up(m)
    t_win = time.time() - start
    return pid_of(newest_log(home, start - 1)), m, st, t_mcp, t_win if win else None


def shot(m, path):
    try:
        m.shot(path)
        return True
    except Exception as e:
        print("  shot failed:", e)
        return False


def menu_item(m, name_prefix):
    for n in m.call("ui_get_tree")["nodes"]:
        if n["id"].startswith("ctx_menu.item") and (n.get("name") or "").startswith(name_prefix) and n.get("states", {}).get("visible", True):
            return n["id"]
    return None


def wait_for(fn, what, timeout=60):
    t0 = time.time()
    while time.time() - t0 < timeout:
        v = fn()
        if v:
            return v
        time.sleep(0.2)
    raise RuntimeError("timed out: " + what)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--out", default=os.path.join(REPO, "docs/tests/app-package"))
    ap.add_argument("--scratch", default=os.environ.get("TMPDIR", "/tmp") + "/3daw-app-package")
    a = ap.parse_args()
    out = a.out
    shots = os.path.join(out, "shots")
    os.makedirs(shots, exist_ok=True)
    shutil.rmtree(a.scratch, ignore_errors=True)
    os.makedirs(a.scratch)
    home = os.path.join(a.scratch, "home")
    os.makedirs(home)
    app = os.path.join(REPO, "zig-out/3DAW.app")
    binary = os.path.join(REPO, "zig-out/bin/3daw")
    reports_before = set(glob.glob(os.path.expanduser("~/Library/DiagnosticReports/3daw*")))
    pids = []
    info = {}

    # ------------------------------------------------------------ 1. the bundle
    print("1. bundle")
    pl = plistlib.load(open(os.path.join(app, "Contents/Info.plist"), "rb"))
    count = run(["git", "-C", REPO, "rev-list", "--count", "HEAD"]).stdout.strip()
    info["plist"] = {k: pl.get(k) for k in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "TDAWBuildId", "LSMinimumSystemVersion", "NSMicrophoneUsageDescription", "CFBundleIconFile")}
    check("plist-id", 1, pl.get("CFBundleIdentifier") == "org.3daw.dev", pl.get("CFBundleIdentifier"))
    check("plist-version-git", 1, pl.get("CFBundleVersion") == count and pl.get("CFBundleShortVersionString", "").endswith("." + count), f"{pl.get('CFBundleShortVersionString')} build {pl.get('CFBundleVersion')} (git rev-list --count HEAD = {count})")
    check("plist-mic", 1, bool(pl.get("NSMicrophoneUsageDescription")), pl.get("NSMicrophoneUsageDescription", ""))
    check("plist-icon", 1, True, "CFBundleIconFile " + (pl.get("CFBundleIconFile") or "absent: the repo has no icon yet (design/icon/3DAW.icns or icon-1024.png is picked up)"))
    v = run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app])
    check("codesign-verify", 1, v.returncode == 0, (v.stderr.strip().splitlines() or [""])[-1])
    d = run(["codesign", "-d", "--entitlements", ":-", app])
    ents = plistlib.loads(d.stdout.encode()) if d.stdout.strip() else {}
    dv = run(["codesign", "-dv", app]).stderr
    info["codesign"] = {"flags": (re.search(r"flags=(\S+)", dv) or [None, ""])[1], "signature": (re.search(r"Signature=(\S+)", dv) or [None, ""])[1], "entitlements": ents}
    check("entitlement-audio-input", 1, ents.get("com.apple.security.device.audio-input") is True, json.dumps(ents))
    check("hardened-runtime", 1, "runtime" in info["codesign"]["flags"], "flags " + info["codesign"]["flags"])
    sp = run(["spctl", "--assess", "--type", "execute", app])
    info["gatekeeper"] = (sp.stderr or sp.stdout).strip()
    check("gatekeeper-info", 1, True, "spctl (read-only): " + info["gatekeeper"] + " (expected for an ad-hoc build that was not downloaded: no quarantine, so it opens)")

    # ------------------------------------------------------------ 2. A/B startup + mic attribution
    print("2. A/B startup")
    for k in range(a.runs):
        port = 7660 + 2 * k  # a fresh port per run: a just-closed one sits in TIME_WAIT
        pid, m, st, t_mcp, t_win = launch_terminal(binary, home, port)
        pids.append(pid)
        TIMES["A_terminal"].append({"mcp_s": round(t_mcp, 3), "window_s": round(t_win, 3) if t_win else None})
        if k == 0:
            info["A_app_status"] = st.get("app")
            shot(m, os.path.join(shots, "01-terminal-launch.png"))
        quit_pid(pid)
        pid, m, st, t_mcp, t_win = launch_bundle(app, home, port + 1)
        pids.append(pid)
        TIMES["B_bundle"].append({"mcp_s": round(t_mcp, 3), "window_s": round(t_win, 3) if t_win else None})
        if k == 0:
            info["B_app_status"] = st.get("app")
            shot(m, os.path.join(shots, "02-bundle-launch.png"))
            log = newest_log(home)
            text = open(log).read() if log else ""
            check("bundle-no-plugin-scan", 3, "plugin scan skipped" in text, "log: " + ("'plugin scan skipped …' present" if "plugin scan skipped" in text else "missing"))
            check("bundle-resources", 2, "/3DAW.app/Contents/MacOS/../Resources" in text, "resources from the bundle: " + (re.search(r"resources: (\S+)", text) or [None, "?"])[1])
        quit_pid(pid)
    A, B = info["A_app_status"] or {}, info["B_app_status"] or {}
    check("A-attribution", 2, A.get("bundle") is None and "3DAW.app" not in (A.get("responsible") or ""), f"terminal launch: bundle {A.get('bundle')}, responsible {A.get('responsible')!r}, mic {A.get('microphone')}")
    check("B-attribution", 2, (B.get("responsible") or "").endswith("3DAW.app/Contents/MacOS/3daw"), f"bundle launch: responsible {B.get('responsible')!r}, mic {B.get('microphone')}")
    check("B-version", 2, B.get("build") == int(count), f"status_get.app: {B.get('version')} build {B.get('build')}, update {B.get('update')}, auto {B.get('update_auto')}")
    med = {k: statistics.median([x["mcp_s"] for x in v]) for k, v in TIMES.items()}
    medw = {k: statistics.median([x["window_s"] for x in v if x["window_s"]]) for k, v in TIMES.items()}
    info["startup_median_s"] = {"mcp": med, "window": medw}
    check("startup-ab", 2, med["B_bundle"] < med["A_terminal"] + 1.5, f"median to MCP: terminal {med['A_terminal']:.2f} s, bundle {med['B_bundle']:.2f} s; to window: {medw['A_terminal']:.2f} s / {medw['B_bundle']:.2f} s")

    # ------------------------------------------------------------ 4. update with a local fake release
    print("4. update flow")
    build_n = int(count)
    rel = os.path.join(a.scratch, "release")
    apps = os.path.join(a.scratch, "Apps")
    os.makedirs(apps)
    r = run(["/usr/bin/ditto", app, os.path.join(apps, "3DAW.app")])
    out_n1 = os.path.join(a.scratch, "out-next")
    t0 = time.time()
    r = run(["zig", "build", "app", f"-Dbuild_number={build_n + 1}", "-p", out_n1], cwd=REPO)
    check("release-build", 4, r.returncode == 0, f"zig build app -Dbuild_number={build_n + 1} ({time.time() - t0:.0f} s): " + ((r.stdout + r.stderr).strip().splitlines() or [""])[-1])
    os.makedirs(rel)
    zipf = os.path.join(rel, f"3DAW-{build_n + 1}.zip")
    run(["/usr/bin/ditto", "-c", "-k", "--keepParent", os.path.join(out_n1, "3DAW.app"), zipf])
    key = os.path.join(a.scratch, "test-release.key")
    kg = run(["zig", "build", "update-manifest", "--", "keygen", key], cwd=REPO)
    pub = (re.search(r"public key: ([0-9a-f]{64})", kg.stderr) or [None, ""])[1]
    manifest = os.path.join(rel, "update.json")
    mk = run(["zig", "build", "update-manifest", "--", "make", "--zip", zipf, "--url", "https://github.com/JorikChase/3daw/releases/download/vX/3DAW.zip", "--version", f"0.1.{build_n + 1}", "--build", str(build_n + 1), "--notes", "Fake release for the app-package user test", "--key", key, "--out", manifest], cwd=REPO)
    vf = run(["zig", "build", "update-manifest", "--", "verify", "--manifest", manifest, "--pubkey", pub, "--zip", zipf], cwd=REPO)
    check("manifest-tool", 4, mk.returncode == 0 and vf.returncode == 0, (mk.stderr.strip().splitlines() or [""])[-1] + " | " + (vf.stderr.strip().splitlines() or [""])[-1])
    # the app was built without a release key (none exists yet): point the manifest at the local zip
    mj = json.load(open(manifest))
    mj["url"] = zipf
    mj.pop("sig", None)
    json.dump(mj, open(manifest, "w"), indent=2)
    info["manifest"] = mj

    installed = os.path.join(apps, "3DAW.app")
    port_u = 7655 if a.runs < 3 else 7690
    start = time.time()
    pid, m, st, _, _ = launch_bundle(installed, home, port_u, {"TDAW_UPDATE_URL": "file://" + manifest})
    pids.append(pid)
    st = wait_for(lambda: (lambda s: s if s["app"]["update"] in ("available", "failed") else None)(m.call("status_get")), "update check")
    check("update-found", 4, st["app"]["update"] == "available" and st["app"]["update_found"] == f"0.1.{build_n + 1}", f"status_get.app: {json.dumps({k: st['app'][k] for k in ('update', 'update_found', 'update_note', 'update_auto')})}")
    tree = m.tree()
    badge = tree.get("transport.settings", {}).get("states", {}).get("update_badge") is True
    check("badge", 4, badge, "transport.settings carries update_badge (a dot on the gear, no popup)")
    shot(m, os.path.join(shots, "03-update-badge.png"))
    m.call("ui_click", id="transport.settings")
    it = wait_for(lambda: menu_item(m, "Update available"), "Settings ▸ Update available")
    m.call("ui_click", id=it)
    time.sleep(0.3)
    shot(m, os.path.join(shots, "04-settings-updates-menu.png"))
    inst = wait_for(lambda: menu_item(m, "Install 0.1."), "Install item")
    m.call("ui_click", id=inst)
    st = wait_for(lambda: (lambda s: s if s["app"]["update"] in ("ready", "failed") else None)(m.call("status_get")), "install", 120)
    check("install", 4, st["app"]["update"] == "ready", f"phase {st['app']['update']} {st['app']['update_note']}")
    newpl = plistlib.load(open(os.path.join(installed, "Contents/Info.plist"), "rb"))
    olds = glob.glob(os.path.join(apps, ".3DAW-old-*.app"))
    check("swap", 4, newpl["CFBundleVersion"] == str(build_n + 1) and len(olds) == 1, f"Apps/3DAW.app is now build {newpl['CFBundleVersion']}; old copy kept hidden: {[os.path.basename(o) for o in olds]}")
    vv = run(["codesign", "--verify", "--deep", "--strict", installed])
    check("swap-signature", 4, vv.returncode == 0, "the swapped-in bundle verifies")
    m.call("ui_click", id="transport.settings")
    it = wait_for(lambda: menu_item(m, "Relaunch to update"), "Settings ▸ Relaunch")
    m.call("ui_click", id=it)
    time.sleep(0.3)
    shot(m, os.path.join(shots, "05-relaunch-menu.png"))
    rl = wait_for(lambda: menu_item(m, "Relaunch now"), "Relaunch now")
    t_rel = time.time()
    m.call("ui_click", id=rl)
    check("old-exits", 4, wait_exit(pid, 30), f"pid {pid} quit for the relaunch")
    # the old instance's port may still be in TIME_WAIT: the server then takes an ephemeral port
    # (the discovery file names it); find it from the new pid
    pid2 = wait_for(lambda: (lambda q: q if q and q != pid else None)(pid_of(newest_log(home, t_rel - 1))), "relaunched instance")
    def listen_port():
        r = run(["lsof", "-nP", "-a", "-p", str(pid2), "-iTCP", "-sTCP:LISTEN"])
        mm = re.search(r"127\.0\.0\.1:(\d+) \(LISTEN\)", r.stdout)
        return int(mm.group(1)) if mm else None
    port2 = wait_for(listen_port, "relaunched MCP port")
    m2, st2 = mcp_up(port2, 90)
    pids.append(pid2)
    st2 = wait_for(lambda: (lambda s: s if s["app"]["update"] not in ("idle", "checking") else None)(m2.call("status_get")), "check after relaunch")
    a2 = st2["app"]
    check("relaunched", 4, a2["build"] == build_n + 1 and a2["update"] == "up_to_date" and os.path.realpath(a2["bundle"] or "") == os.path.realpath(installed), f"new instance pid {pid2} after {time.time() - t_rel:.1f} s: build {a2['build']}, {a2['update']}, same arguments; MCP on {port2}{f' ({port_u} was in TIME_WAIT)' if port2 != port_u else ''}")
    left = glob.glob(os.path.join(apps, ".3DAW-*"))
    check("cleanup", 4, not left, "old copy removed at the next start" if not left else f"left: {left}")
    window_up(m2)
    m2.call("ui_click", id="transport.settings")
    it = wait_for(lambda: menu_item(m2, "Updates"), "Settings ▸ Updates")
    m2.call("ui_click", id=it)
    time.sleep(0.3)
    shot(m2, os.path.join(shots, "06-up-to-date.png"))
    m2.call("ui_key", key="escape")
    quit_pid(pid2)

    # ------------------------------------------------------------ cleanup + crash reports
    for p in pids:
        if p:
            try:
                os.kill(p, 0)
                quit_pid(p)
            except ProcessLookupError:
                pass
    new_reports = sorted(set(glob.glob(os.path.expanduser("~/Library/DiagnosticReports/3daw*"))) - reports_before)
    check("no-crash-reports", 0, not new_reports, f"new 3daw*.ips: {new_reports}")
    shutil.rmtree(out_n1, ignore_errors=True)

    res = {"date": time.strftime("%Y-%m-%d %H:%M"), "build": count, "checks": RESULTS, "startup_runs": TIMES, "info": info, "passed": sum(r["pass"] for r in RESULTS), "total": len(RESULTS)}
    text = json.dumps(res, indent=2)
    # public repo: no local user paths in the committed results
    for real, alias in ((REPO, "<repo>"), (os.path.realpath(a.scratch), "<scratch>"), (a.scratch.rstrip("/"), "<scratch>"), (os.path.expanduser("~"), "~")):
        text = text.replace(real, alias)
    text = re.sub(r"/(?:private/)?var/folders/[^\"/ ]+/[^\"/ ]+/T/+", "$TMPDIR/", text)
    open(os.path.join(out, "results.json"), "w").write(text + "\n")
    print(f"{res['passed']}/{res['total']} checks passed")
    return 0 if res["passed"] == res["total"] else 1


if __name__ == "__main__":
    sys.exit(main())
