"""Shared fixtures for cases: synthesised media, a small demo song, pixel goldens."""
import json, os, shutil, subprocess

import harness as H
from cases import GOLDEN_DIR

Q = H.PPQ  # ticks per quarter note
BAR = 4 * Q

# ------------------------------------------------------------------ media

_SECONDS = {"kick": 4.0, "chord": 4.0, "sine": 2.0, "noise": 2.0}


def media(ctx, kind):
    """Synthesise (once per run) and import a WAV from the run folder. Never touches library or
    cloud files: the path is guarded, and the bytes are generated here."""
    path = os.path.join(ctx.media_dir, f"{kind}.wav")
    if not os.path.exists(path):
        H.write_wav(path, H.synth(kind, seconds=_SECONDS.get(kind, 2.0)))
    H.guard_path(path, [ctx.root])
    return ctx.m.call("media_import", path=path)["media"]


def track(ctx, name, kind="audio", color=0x5D7187):
    args = {"name": name, "color": color}
    if kind != "audio":
        args["kind"] = kind
    return ctx.m.call("track_add", **args)["created"]


def demo_song(ctx, bars=4):
    """Two audio tracks (Kick, Chords) with one clip each over `bars` bars (120 BPM default)."""
    m = ctx.m
    kick, chord = media(ctx, "kick"), media(ctx, "chord")
    t1, t2 = track(ctx, "Kick", color=0xF2A33A), track(ctx, "Chords", color=0x4CC2D6)
    c1 = m.call("clip_add", track=t1, media=kick, start=0, length=bars * BAR, name="kick")["created"]
    c2 = m.call("clip_add", track=t2, media=chord, start=0, length=bars * BAR, name="chords")["created"]
    return {"tracks": [t1, t2], "clips": [c1, c2], "media": {"kick": kick, "chord": chord}}


def project(ctx):
    return ctx.m.call("project_get")


def user_tracks(p):
    return [t for t in p.get("tracks", []) if t.get("role") != "main"]


def track_by_id(p, tid):
    return next((t for t in p.get("tracks", []) if t.get("id") == tid), None)


# ------------------------------------------------------------------ pixel goldens

# Nodes whose pixels change on their own (clock, meters, CPU/status line): masked in goldens.
DYNAMIC_NODES = ("transport.position", "transport.status", "transport.meter", "status_line", "arrangement.playhead")
DYNAMIC_SUFFIXES = (".header.meter", ".display")  # track meters, analysis displays
GOLDEN_WIDTH = 720  # goldens are stored at 720 px wide: small in git, robust to text AA


def _resize(png_path, width, out_path):
    """macOS `sips` (fast, deterministic on one machine); Python box filter elsewhere."""
    if shutil.which("sips"):
        r = subprocess.run(["sips", "--resampleWidth", str(width), png_path, "--out", out_path], capture_output=True, timeout=30)
        if r.returncode == 0:
            with open(out_path, "rb") as f:
                return H.png_decode(f.read())
    with open(png_path, "rb") as f:
        img = H.png_decode(f.read())
    k = max(1, img[0] // width)
    return H.downscale(img, k)


def small_shot(ctx, name, node=None, width=GOLDEN_WIDTH):
    """Screenshot, attach a `width`-px copy only (full frames are ~20 MB); returns the image."""
    png = ctx.m.screenshot(node)
    full = os.path.join(ctx.root, "shot-full.png")
    with open(full, "wb") as f:
        f.write(png)
    small_path = os.path.join(ctx.root, "shot-small.png")
    img = _resize(full, width, small_path)
    ctx.run.attach(name, H.png_encode(*img))
    return img


def not_blank(img, min_levels=6):
    """More than a handful of distinct grey levels: the frame has content (not a cleared window)."""
    w, h, px = img
    levels = {px[i] // 8 for i in range(0, len(px), 4 * 97)}
    return len(levels) >= min_levels


def masks_for(tree, img_w, extra=()):
    win_w = tree["window"]["w"]
    s = img_w / win_w
    rects = []
    for n in tree.get("nodes", []):
        nid = n.get("id", "")
        val = n.get("value") if isinstance(n.get("value"), dict) else {}
        # installed plug-ins (scanned from /Library/Audio/Plug-Ins, asynchronously): per machine
        machine = val.get("section") == "plugin"
        if (machine or nid.startswith(DYNAMIC_NODES + tuple(extra)) or nid.endswith(DYNAMIC_SUFFIXES)) and H.visible(n):
            x, y, w, h = n["bounds"]
            rects.append((int(x * s) - 2, int(y * s) - 2, int(w * s) + 4, int(h * s) + 4))
    # the CPU readout has no node: right edge - 260 pt, 56 x 24, in the transport bar (view.zig)
    rects.append((int((win_w - 262) * s), 0, int(60 * s), int(40 * s)))
    return rects


def golden(ctx, look, screen, threshold=24, max_fraction=0.006, extra_masks=()):
    """Screenshot now, compare with tests/e2e/goldens/<look>/<screen>.png.

    A pixel differs when any channel moves by more than `threshold` (0-255); the screen passes
    when at most `max_fraction` of the unmasked pixels differ. --update-goldens writes the
    golden instead. A missing golden is a failed check (with the candidate attached)."""
    tree = ctx.tree()
    png = ctx.m.screenshot()
    full = os.path.join(ctx.root, "golden-full.png")
    with open(full, "wb") as f:
        f.write(png)
    cur = _resize(full, GOLDEN_WIDTH, os.path.join(ctx.root, "golden-small.png"))
    small_path = ctx.run.attach(f"{look}-{screen}.png", H.png_encode(*cur))
    masks = masks_for(tree, cur[0], extra_masks)
    gpath = os.path.join(GOLDEN_DIR, look, f"{screen}.png")
    if ctx.update_goldens:
        os.makedirs(os.path.dirname(gpath), exist_ok=True)
        with open(gpath, "wb") as f:
            f.write(H.png_encode(*cur))
        ctx.check(True, f"golden {look}/{screen} written")
        return
    if not os.path.exists(gpath):
        ctx.check(False, f"golden {look}/{screen} exists", f"run with --update-goldens; candidate {small_path}")
        return
    with open(gpath, "rb") as f:
        ref = H.png_decode(f.read())
    frac, diff, worst = H.pixel_diff(ref, cur, threshold=threshold, masks=masks)
    if diff is not None and frac > 0:
        ctx.run.attach(f"{look}-{screen}-diff.png", H.png_encode(*diff))
    ctx.check(frac <= max_fraction, f"golden {look}/{screen}: {frac * 100:.2f}% px differ (≤ {max_fraction * 100:.1f}%)",
              {"fraction": round(frac, 5), "worst_delta": worst, "size": [cur[0], cur[1]], "golden": [ref[0], ref[1]]})
