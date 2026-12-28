#!/usr/bin/env python3
"""D192: a project from before blocks sounds bit-identical in this build.

    python3 scripts/usertest_timeline_compat.py --old PATH_TO_OLDER_3daw [--new zig-out/bin/3daw]

The older build makes a synthetic project with every shaper module as a track lane, a clip lane and
a hosted module, saves it and renders it. The new build opens that file and renders it; the two
WAVs must hold the same samples. Both run --headless --no-audio with a scratch HOME.
"""
import argparse, os, shutil, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from usertest_lib import launch, Q  # noqa: E402
from theme_shots import Mcp, write_wav, synth  # noqa: E402
from usertest_render import read_wav  # noqa: E402

KINDS = ["volume", "time", "pan", "filter_cutoff", "width", "drive", "crush", "liquid", "pitch", "noise"]


class App:
    def __init__(self, binary, home):
        self.p, port, self.folder = launch(binary, home, args=("--headless",))
        self.m = Mcp(port)
        self.m.rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "compat", "version": "0"}})

    def close(self):
        self.p.terminate()
        try:
            self.p.wait(timeout=15)
        except Exception:
            self.p.kill()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--old", required=True)
    ap.add_argument("--new", default="zig-out/bin/3daw")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="3daw-compat-")
    try:
        wav = os.path.join(tmp, "a.wav")
        write_wav(wav, synth("vox", seconds=8.0, bpm=120))
        old = App(a.old, os.path.join(tmp, "h1"))
        try:
            c = old.m.call
            med = c("media_import", path=wav)["media"]
            for k in KINDS:
                t = c("track_add", name=k)["created"]
                cl = c("clip_add", track=t, media=med, start=Q // 3, length=12 * Q, name=k)["created"]
                dev = c("device_add", track=t, kind="shaper")["created"]
                curve = {"rate": "eighth", "points": [{"x": 0, "y": 1}, {"x": 0.4, "y": 0.2, "bend": 0.5}, {"x": 1, "y": 0.8}]}
                for lane in (c("lane_add", track=t, target=k)["created"], c("lane_add", track=t, clip=cl, target=k)["created"], c("shaper_module_add", device=dev, target=k)["created"]):
                    c("shape_set", target=lane, shape=dict(curve, target=k))
            path = os.path.join(tmp, "song.3daw")
            c("project_save", path=path)
            c("render_offline", start=0, end=16 * Q, path=os.path.join(tmp, "old.wav"))
        finally:
            old.close()
        new = App(a.new, os.path.join(tmp, "h2"))
        try:
            new.m.call("project_open", path=path)
            lanes = sum(len(t.get("lanes", [])) for t in new.m.call("project_get")["tracks"])
            new.m.call("render_offline", start=0, end=16 * Q, path=os.path.join(tmp, "new.wav"))
        finally:
            new.close()
        A, B = read_wav(os.path.join(tmp, "old.wav"))[1], read_wav(os.path.join(tmp, "new.wav"))[1]
        peak = max(abs(x) for x in A[0])
        diff = max((abs(x - y) for ca, cb in zip(A, B) for x, y in zip(ca, cb)), default=0)
        ok = len(A[0]) == len(B[0]) and diff == 0 and peak > 0.01 and lanes >= 3 * len(KINDS)
        print(f"{'PASS' if ok else 'FAIL'}: {lanes} lanes, {len(A[0])} / {len(B[0])} frames, peak {peak:.3f}, max difference {diff}")
        return 0 if ok else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
