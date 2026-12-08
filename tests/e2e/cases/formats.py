"""File formats: .als (Ableton Live 12) and AAF (Pro Tools) export -> import round trips,
compared on the project model and on offline renders."""
import gzip, math, os

import harness as H
from cases import case
from cases import common as C

Q = C.Q


def _song(ctx):
    """Tempo 128, three tracks with gain/pan/mute, clips at different starts/offsets, an EQ."""
    m = ctx.m
    m.call("project_set_tempo", bpm=128)
    kick, chord, sine = C.media(ctx, "kick"), C.media(ctx, "chord"), C.media(ctx, "sine")
    t1, t2, t3 = C.track(ctx, "Kick"), C.track(ctx, "Chords"), C.track(ctx, "Tone")
    m.call("clip_add", track=t1, media=kick, start=0, length=4 * Q, name="kick A")
    m.call("clip_add", track=t1, media=kick, start=4 * Q, length=2 * Q, offset=12000, name="kick B")
    m.call("clip_add", track=t2, media=chord, start=2 * Q, length=4 * Q, name="pad")
    m.call("clip_add", track=t3, media=sine, start=Q, length=2 * Q, name="tone")
    m.call("track_set_gain", track=t2, db=-6)
    m.call("track_set_pan", track=t2, pan=-0.5)
    m.call("track_set_mute", track=t3, on=True)
    m.call("device_add", track=t2, kind="eq")
    return [t1, t2, t3]


def _summary(p):
    out = []
    for t in C.user_tracks(p):
        clips = sorted((c["start"], c["length"]) for c in t.get("clips", []) if c.get("lane", 0) in (0, None))
        out.append({"name": t["name"], "gain": round(t.get("gain_db", 0), 1), "pan": round(t.get("pan", 0), 2), "mute": t.get("mute"), "clips": clips,
                    "devices": [d.get("kind") for d in t.get("devices", [])]})
    return {"tempo": round(p.get("tempo_bpm", 0), 3), "tracks": out}


def _wait_job(ctx, what):
    H.wait_until(ctx.run, lambda: ctx.m.call("status_get").get("job") is None, f"{what} job finished", interval=0.2)


def _residual_db(a, b):
    n = min(len(a), len(b))
    if n == 0:
        return 0.0
    d = max(abs(a[i] - b[i]) for i in range(n))
    return -999.0 if d == 0 else 20 * math.log10(d)


@case("als_roundtrip", cap=150, tags=("formats",), order=40)
def als_roundtrip(ctx):
    """.als export -> open -> export again: tracks, clips, mixer, tempo, EQ and audio survive"""
    m = ctx.m
    _song(ctx)
    src = _summary(C.project(ctx))
    with ctx.step("render the original", cap=60):
        sr, ch, ref, _ = ctx.render(0, 8 * Q, "als-orig.wav")
        ctx.check(H.peak_db(ref) > -40, "original render has audio", H.peak_db(ref))
    with ctx.step("export .als", cap=30):
        path = ctx.file("roundtrip.als")
        r = m.call("project_export_als", path=path)
        ctx.check(r.get("ok") and r.get("tracks") == 3, "export report: 3 tracks", r)
        ctx.check(r.get("audio_clips") == 4, "export report: 4 audio clips", r.get("audio_clips"))
        with open(path, "rb") as f:
            xml = gzip.decompress(f.read())
        ctx.check(b"<Ableton" in xml[:400] and b"AudioTrack" in xml, ".als is gzipped Live XML with audio tracks", xml[:120])
        ctx.run.case["artifacts"].append(path)
    with ctx.step("open the .als", cap=60):
        folder = os.path.join(ctx.root, "imports", "als", "Roundtrip.3daw")
        os.makedirs(os.path.dirname(folder), exist_ok=True)
        rep = m.call("project_open_als", path=path, folder=folder)
        _wait_job(ctx, "open .als")
        ctx.silence_main()
        ctx.check(rep.get("ok") is not False, "import report ok", {k: rep.get(k) for k in ("ok", "tracks", "clips", "skipped", "missing")})
        ctx.check(not rep.get("missing"), "no missing media", rep.get("missing"))
        got = _summary(C.project(ctx))
        ctx.check(got["tempo"] == src["tempo"], f"tempo {got['tempo']} == {src['tempo']}")
        ctx.check([t["name"] for t in got["tracks"]] == [t["name"] for t in src["tracks"]], "track names and order", [t["name"] for t in got["tracks"]])
        for a, b in zip(src["tracks"], got["tracks"]):
            ctx.check(a["clips"] == b["clips"], f"{a['name']}: clip starts/lengths", {"src": a["clips"], "got": b["clips"]})
            ctx.check((a["gain"], a["pan"], a["mute"]) == (b["gain"], b["pan"], b["mute"]), f"{a['name']}: gain/pan/mute", {"src": (a["gain"], a["pan"], a["mute"]), "got": (b["gain"], b["pan"], b["mute"])})
        ctx.check("eq" in got["tracks"][1]["devices"], "EQ survives (native device written as Live EQ Eight)", got["tracks"][1]["devices"])
    with ctx.step("render the reopened set", cap=60):
        sr2, ch2, again, _ = ctx.render(0, 8 * Q, "als-reopened.wav")
        res = _residual_db(ref, again)
        ctx.check((sr2, ch2) == (sr, ch), "same render format", (sr, ch, sr2, ch2))
        ctx.check(res <= -60, f"null test original vs reopened: residual peak {res:.1f} dBFS (≤ -60)")
    with ctx.step("export again: same counts", cap=30):
        r2 = m.call("project_export_als", path=ctx.file("roundtrip-2.als"))
        same = {k: (r.get(k), r2.get(k)) for k in ("tracks", "audio_clips", "midi_clips", "plugins") if r.get(k) != r2.get(k)}
        ctx.check(not same, "second export reports the same counts", same)


@case("aaf_roundtrip", cap=150, tags=("formats",), order=41)
def aaf_roundtrip(ctx):
    """AAF export (embedded and linked) -> import: tracks, clips, offsets, fades, clip gain"""
    m = ctx.m
    tracks = _song(ctx)
    p = C.project(ctx)
    first = C.track_by_id(p, tracks[0])["clips"][0]
    m.call("clip_set_fades", clip=first["id"], fade_in=Q // 4, fade_out=Q // 2)
    m.call("clip_set_gain", clip=first["id"], db=-3)
    m.call("track_set_mute", track=tracks[2], on=False)  # AAF does not carry mute
    src = _summary(C.project(ctx))
    sr, ch, ref, _ = ctx.render(0, 8 * Q, "aaf-orig.wav")
    m.call("project_save", path=ctx.project_path)  # reopened between the two exports
    for embed in (True, False):
        tag = "embedded" if embed else "linked"
        with ctx.step(f"export {tag}", cap=40):
            path = ctx.file(f"roundtrip-{tag}.aaf")
            r = m.call("project_export_aaf", path=path, embed=embed)
            ctx.check(r.get("ok") and r.get("media") == tag, f"{tag}: export report", {k: r.get(k) for k in ("ok", "media", "tracks", "clips", "fades", "clip_gain", "missing_media")})
            ctx.check(r.get("tracks") == 3 and r.get("clips") == 4, f"{tag}: 3 tracks, 4 clips", (r.get("tracks"), r.get("clips")))
            ctx.check((r.get("fades") or 0) >= 1 and (r.get("clip_gain") or 0) >= 1, f"{tag}: fades and clip gain written", (r.get("fades"), r.get("clip_gain")))
            with open(path, "rb") as f:
                ctx.check(f.read(8) == bytes.fromhex("d0cf11e0a1b11ae1"), f"{tag}: compound file (AAF) signature")
            ctx.run.case["artifacts"].append(path)
        with ctx.step(f"import {tag}", cap=60):
            folder = os.path.join(ctx.root, "imports", f"aaf-{tag}", "FromAAF.3daw")
            os.makedirs(os.path.dirname(folder), exist_ok=True)
            rep = m.call("project_open_aaf", path=path, folder=folder)
            _wait_job(ctx, "open AAF")
            ctx.silence_main()
            ctx.check(not rep.get("missing"), f"{tag}: no missing media", rep.get("missing"))
            got = _summary(C.project(ctx))
            ctx.check(abs(got["tempo"] - src["tempo"]) < 0.01, f"{tag}: tempo", (got["tempo"], src["tempo"]))
            ctx.check([t["name"] for t in got["tracks"]] == [t["name"] for t in src["tracks"]], f"{tag}: track names", [t["name"] for t in got["tracks"]])
            for a, b in zip(src["tracks"], got["tracks"]):
                ctx.check(a["clips"] == b["clips"], f"{tag} {a['name']}: clips sample-exact", {"src": a["clips"], "got": b["clips"]})
            gp = C.project(ctx)
            c0 = sorted(C.user_tracks(gp)[0]["clips"], key=lambda c: c["start"])[0]
            ctx.check(c0.get("fade_in") == Q // 4 and c0.get("fade_out") == Q // 2, f"{tag}: fades", (c0.get("fade_in"), c0.get("fade_out")))
            ctx.check(abs(c0.get("gain_db", 0) + 3) < 0.05, f"{tag}: clip gain -3 dB", c0.get("gain_db"))
            _, _, again, _ = ctx.render(0, 8 * Q, f"aaf-{tag}.wav")
            res = _residual_db(ref, again)
            ctx.check(res <= -60, f"{tag}: null test vs original: residual {res:.1f} dBFS (≤ -60)")
        if embed:  # back to the source project for the linked export
            m.call("project_open", path=ctx.project_path)
            _wait_job(ctx, "reopen source")
            ctx.silence_main()
            ctx.check(_summary(C.project(ctx)) == src, "source project reopened unchanged")
