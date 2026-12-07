#!/usr/bin/env python3
"""python3 -I test_ptinfo.py  — checks ptinfo.py against the synthetic fixture and timecode maths."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ptinfo as P

here = os.path.dirname(os.path.abspath(__file__))
s = P.parse(P.read_text(os.path.join(here, "fixtures", "synthetic-session-info.txt")))
assert [t.name for t in s.tracks] == ["Kick", "Vox", "Bass"], s.tracks
k = s.tracks[0]
assert k.comments == "close mic" and k.plugins == ["EQ3 7-Band"]
assert k.clips[0].start_samples == 0 and k.clips[0].end_samples == 96000  # 1h TC start subtracted
assert k.clips[1].muted and not k.clips[0].muted
v = s.tracks[1]
assert v.user_delay_samples == -12 and v.state == ["Solo"]
assert v.clips[0].start_samples == round((1 + 12 / 25) * 48000)
assert {c.channel for c in v.clips} == {1, 2}
assert s.tracks[2].state == ["Inactive", "Hidden"]
assert [m.samples for m in s.markers] == [0, 192000] and s.markers[1].comments == "first take"
assert len(s.files_online) == 2 and len(s.files_offline) == 1 and len(s.plugins) == 1
d = P.to_3daw(s)
assert d["tracks"][2]["inactive"] and d["tracks"][1]["solo"] and d["missing_media"] == ["Bass_DI.wav"]

# timecode maths
ctx = P.TimeCtx(48000, "29.97 Drop Frame", "00:00:00;00")
assert P.tc_to_frames("00:01:00;02", 30, True) == 1800       # first frame after the drop
assert P.tc_to_frames("00:10:00;00", 30, True) == 17982      # 10 min drop-frame
assert ctx.to_samples("00:00:01;00")[0] == round(30 / (30000 / 1001) * 48000)
assert P.TimeCtx(48000).to_samples("1:30.500") == (4344000, "min:sec")
assert P.TimeCtx(48000).to_samples("12345") == (12345, "samples")
assert P.TimeCtx(48000).to_samples("5| 1| 000")[0] is None
assert P.section_name("T R A C K  L I S T I N G") == "TRACK LISTING"
assert P.section_name("P L U G - I N S  L I S T I N G") == "PLUG-INS LISTING"
assert P.section_name("TRACK NAME:\tKick") is None
print("ok: ptinfo synthetic fixture + timecode maths")

# fade pseudo-rows fold into the neighbouring clip
fx = P.parse("SESSION NAME:\tF\nSAMPLE RATE:\t48000\nTIMECODE FORMAT:\t25 Frame\n\n\nT R A C K  L I S T I N G\n"
             "TRACK NAME:\tA\nCOMMENTS:\t\nUSER DELAY:\t0 Samples\nSTATE: \nPLUG-INS: \n"
             "CHANNEL \tEVENT   \tCLIP NAME\tSTART TIME\tEND TIME\tDURATION\tSTATE\n"
             "1\t1\t(fade in)\t     100\t     200\t     100\tUnmuted\n"
             "1\t2\tA1\t     200\t     900\t     700\tUnmuted\n"
             "1\t3\t(cross fade)\t     900\t    1000\t     100\tUnmuted\n"
             "1\t4\tA2\t    1000\t    2000\t    1000\tUnmuted\n"
             "1\t5\t(fade out)\t    2000\t    2100\t     100\tUnmuted\n")
lane = P.to_3daw(fx)["tracks"][0]["clips_by_channel"][1]
assert [c["name"] for c in lane] == ["A1", "A2"], lane
assert lane[0]["fade_in"] == 100 and lane[0]["xfade_out"] == 100 and lane[1]["xfade_in"] == 100 and lane[1]["fade_out"] == 100

# optional: public exports (MIT, orchetect/swift-daw-file-tools) if a folder is given in PTINFO_SAMPLES
d = os.environ.get("PTINFO_SAMPLES")
if d:
    n = 0
    for f in sorted(os.listdir(d)):
        if f.startswith("SessionText_") and f.endswith(".txt"):
            s2 = P.parse(P.read_text(os.path.join(d, f)))
            assert s2.header.get("SESSION NAME"), f
            assert not s2.warnings, (f, s2.warnings)
            n += 1
    print(f"ok: {n} public sample exports parsed without warnings")
