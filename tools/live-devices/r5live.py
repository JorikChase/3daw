"""Live side of the R5lab pass: snippets for LiveBridge's `live_eval_python`, run one at a time.

Safety (report §3d/§3e incidents): every snippet first checks that the open set is the scratch
R5lab copy and that Main is at -inf, and stops otherwise. Main is set to -inf and read back before
anything plays; stems are recorded at Post Mixer (pre-Main) and summed offline; the metronome is off.
Never change Live's Preferences or the system volume. Quit Live's save prompt with button 0
(Don't Save; 1 = Cancel, 2 = Save).

Open the set in the background first:  open -g -a "Ableton Live 12 Suite" "<out>/R5 Project/R5lab.als"
Then run, in order: GUARD + SETUP, GUARD + ROUTE, GUARD + CHECK, GUARD + RECORD; wait END beats
(tempo 120); GUARD + STOP; GUARD + FILES.  Replace <SET> with the absolute path of R5lab.als.
"""

GUARD = r'''
EXPECT = "<SET>"
assert song.file_path == EXPECT, "unexpected set: %r" % song.file_path
mv = song.master_track.mixer_device.volume
if mv.value != mv.min:
    song.stop_playing(); mv.value = mv.min
assert mv.value == mv.min, "Main not at -inf: %s" % str(mv)
'''

SETUP = r'''
song.metronome = False
tests = [t for t in song.tracks if t.has_midi_input]
for t in tests:
    r = song.create_audio_track(-1)
    r.name = "R " + t.name
result = dict(main=str(mv), tests=len(tests), tracks=len(song.tracks))
'''

ROUTE = r'''
recs = [t for t in song.tracks if t.name.startswith("R ")]
bad = []
for r in recs:
    src = r.name[2:]
    opts = [x for x in r.available_input_routing_types if x.display_name == src]
    if len(opts) != 1: bad.append(r.name); continue
    r.input_routing_type = opts[0]
result = dict(main=str(mv), routed=len(recs) - len(bad), bad=bad)
'''

CHECK = r'''
recs = [t for t in song.tracks if t.name.startswith("R ")]
bad = []
for r in recs:
    ch = [x for x in r.available_input_routing_channels if x.display_name == "Post Mixer"]
    if len(ch) != 1: bad.append(r.name); continue
    r.input_routing_channel = ch[0]
    r.current_monitoring_state = 2  # Off: recorders output nothing
    r.arm = True
result = dict(main=str(mv), armed=sum(1 for r in recs if r.arm), bad=bad, metronome=song.metronome)
'''

RECORD = r'''
END = 35 + 2
assert not song.metronome
song.loop = False
song.punch_in = True; song.punch_out = True
song.loop_start = 0; song.loop_length = END
song.current_song_time = 0
song.record_mode = True
song.start_playing()
result = dict(main=str(mv), playing=song.is_playing)
'''

STOP = r'''
song.stop_playing(); song.record_mode = False
for r in song.tracks:
    if r.name.startswith("R "): r.arm = False
result = dict(main=str(mv), playing=song.is_playing)
'''

FILES = r'''
result = {r.name[2:]: [c.file_path for c in r.arrangement_clips] for r in song.tracks if r.name.startswith("R ")}
'''
